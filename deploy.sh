#!/bin/bash

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/deploy_$(date +%Y%m%d_%H%M%S).log"
TEMP_DIR="${SCRIPT_DIR}/.deploy_tmp"
CLEANUP_MODE=false


readonly EXIT_SUCCESS=0
readonly EXIT_INVALID_INPUT=1
readonly EXIT_CLONE_FAILED=2
readonly EXIT_SSH_FAILED=3
readonly EXIT_DEPLOY_FAILED=4
readonly EXIT_NGINX_FAILED=5
readonly EXIT_VALIDATION_FAILED=6


log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[${timestamp}] [${level}] ${message}" | tee -a "${LOG_FILE}"
}

log_info() {
    echo -e "[INFO] $*" | tee -a "${LOG_FILE}"
}

log_success() {
    echo -e "[SUCCESS] $*" | tee -a "${LOG_FILE}"
}

log_warning() {
    echo -e "[WARNING] $*" | tee -a "${LOG_FILE}"
}

log_error() {
    echo -e "[ERROR] $*" | tee -a "${LOG_FILE}"
}


cleanup_on_exit() {
    local exit_code=$?
    if [ ${exit_code} -ne 0 ]; then
        log_error "Script failed with exit code: ${exit_code}"
        log_info "Check log file for details: ${LOG_FILE}"
    fi
    
    if [ -d "${TEMP_DIR}" ]; then
        rm -rf "${TEMP_DIR}"
    fi
}

trap cleanup_on_exit EXIT
trap 'log_error "Script interrupted by user"; exit 130' INT TERM


validate_url() {
    local url="$1"
    if [[ ! "${url}" =~ ^https?:// ]]; then
        return 1
    fi
    return 0
}

validate_ip() {
    local ip="$1"
    if [[ "${ip}" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        return 0
    fi
    return 1
}

validate_port() {
    local port="$1"
    if [[ "${port}" =~ ^[0-9]+$ ]] && [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ]; then
        return 0
    fi
    return 1
}

validate_file_exists() {
    local file="$1"
    if [ ! -f "${file}" ]; then
        log_error "File not found: ${file}"
        return 1
    fi
    return 0
}


collect_parameters() {
    log_info "=== Collecting Deployment Parameters ==="
    
    while true; do
        read -rp "Enter Git Repository URL: " GIT_REPO_URL
        if validate_url "${GIT_REPO_URL}"; then
            break
        else
            log_error "Invalid URL format. Please enter a valid HTTP/HTTPS URL."
        fi
    done
    
    read -rsp "Enter Personal Access Token (PAT): " GIT_PAT
    echo
    if [ -z "${GIT_PAT}" ]; then
        log_error "PAT cannot be empty"
        exit ${EXIT_INVALID_INPUT}
    fi
    
    read -rp "Enter branch name [main]: " GIT_BRANCH
    GIT_BRANCH="${GIT_BRANCH:-main}"
    
    read -rp "Enter remote server username: " SSH_USER
    if [ -z "${SSH_USER}" ]; then
        log_error "Username cannot be empty"
        exit ${EXIT_INVALID_INPUT}
    fi
    
    while true; do
        read -rp "Enter remote server IP address: " SERVER_IP
        if validate_ip "${SERVER_IP}"; then
            break
        else
            log_error "Invalid IP address format"
        fi
    done
    
    while true; do
        read -rp "Enter SSH private key path [~/.ssh/id_rsa]: " SSH_KEY_PATH
        SSH_KEY_PATH="${SSH_KEY_PATH:-${HOME}/.ssh/id_rsa}"
        SSH_KEY_PATH="${SSH_KEY_PATH/#\~/$HOME}"
        if validate_file_exists "${SSH_KEY_PATH}"; then
            break
        fi
    done
    
    while true; do
        read -rp "Enter application internal port: " APP_PORT
        if validate_port "${APP_PORT}"; then
            break
        else
            log_error "Invalid port number (1-65535)"
        fi
    done
    
    REPO_NAME=$(basename "${GIT_REPO_URL}" .git)
    PROJECT_DIR="${TEMP_DIR}/${REPO_NAME}"
    
    log_success "All parameters collected successfully"
}


clone_repository() {
    log_info "=== Cloning Repository ==="
    
    mkdir -p "${TEMP_DIR}"
    
    local auth_url
    auth_url=$(echo "${GIT_REPO_URL}" | sed "s|https://|https://${GIT_PAT}@|")
    
    if [ -d "${PROJECT_DIR}/.git" ]; then
        log_info "Repository already exists, pulling latest changes..."
        cd "${PROJECT_DIR}" || exit ${EXIT_CLONE_FAILED}
        
        if ! git pull origin "${GIT_BRANCH}" 2>&1 | tee -a "${LOG_FILE}"; then
            log_error "Failed to pull latest changes"
            exit ${EXIT_CLONE_FAILED}
        fi
    else
        log_info "Cloning repository..."
        if ! git clone -b "${GIT_BRANCH}" "${auth_url}" "${PROJECT_DIR}" 2>&1 | tee -a "${LOG_FILE}"; then
            log_error "Failed to clone repository"
            exit ${EXIT_CLONE_FAILED}
        fi
        cd "${PROJECT_DIR}" || exit ${EXIT_CLONE_FAILED}
    fi
    
    log_success "Repository ready at: ${PROJECT_DIR}"
}

verify_docker_files() {
    log_info "=== Verifying Docker Configuration Files ==="
    
    if [ -f "${PROJECT_DIR}/docker-compose.yml" ] || [ -f "${PROJECT_DIR}/docker-compose.yaml" ]; then
        COMPOSE_FILE="${PROJECT_DIR}/docker-compose.yml"
        [ -f "${PROJECT_DIR}/docker-compose.yaml" ] && COMPOSE_FILE="${PROJECT_DIR}/docker-compose.yaml"
        DEPLOYMENT_TYPE="compose"
        log_success "Found docker-compose file: ${COMPOSE_FILE}"
    elif [ -f "${PROJECT_DIR}/Dockerfile" ]; then
        DEPLOYMENT_TYPE="dockerfile"
        log_success "Found Dockerfile"
    else
        log_error "No Dockerfile or docker-compose.yml found in repository"
        exit ${EXIT_CLONE_FAILED}
    fi
}


test_ssh_connection() {
    log_info "=== Testing SSH Connection ==="
    
    local ssh_opts="-i ${SSH_KEY_PATH} -o StrictHostKeyChecking=no -o ConnectTimeout=10"
    
    if ! ssh ${ssh_opts} "${SSH_USER}@${SERVER_IP}" "echo 'SSH connection successful'" 2>&1 | tee -a "${LOG_FILE}"; then
        log_error "Failed to establish SSH connection"
        exit ${EXIT_SSH_FAILED}
    fi
    
    log_success "SSH connection verified"
}


setup_remote_environment() {
    log_info "=== Setting Up Remote Environment ==="
    
    local ssh_cmd="ssh -i ${SSH_KEY_PATH} -o StrictHostKeyChecking=no ${SSH_USER}@${SERVER_IP}"
    
    log_info "Updating system packages..."
    ${ssh_cmd} "sudo apt-get update -y" 2>&1 | tee -a "${LOG_FILE}" || true
    
    log_info "Installing Docker..."
    ${ssh_cmd} "
        if ! command -v docker &> /dev/null; then
            curl -fsSL https://get.docker.com -o get-docker.sh
            sudo sh get-docker.sh
            rm get-docker.sh
        else
            echo 'Docker already installed'
        fi
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Installing Docker Compose..."
    ${ssh_cmd} "
        if ! command -v docker-compose &> /dev/null; then
            sudo curl -L \"https://github.com/docker/compose/releases/latest/download/docker-compose-\$(uname -s)-\$(uname -m)\" -o /usr/local/bin/docker-compose
            sudo chmod +x /usr/local/bin/docker-compose
        else
            echo 'Docker Compose already installed'
        fi
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Installing Nginx..."
    ${ssh_cmd} "
        if ! command -v nginx &> /dev/null; then
            sudo apt-get install -y nginx
        else
            echo 'Nginx already installed'
        fi
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Adding user to Docker group..."
    ${ssh_cmd} "
        if ! groups ${SSH_USER} | grep -q docker; then
            sudo usermod -aG docker ${SSH_USER}
            echo 'User added to Docker group'
        else
            echo 'User already in Docker group'
        fi
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Enabling and starting services..."
    ${ssh_cmd} "
        sudo systemctl enable docker
        sudo systemctl start docker
        sudo systemctl enable nginx
        sudo systemctl start nginx
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Verifying installations..."
    ${ssh_cmd} "
        echo 'Docker version:' && docker --version
        echo 'Docker Compose version:' && docker-compose --version
        echo 'Nginx version:' && nginx -v
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_success "Remote environment setup completed"
}


deploy_application() {
    log_info "=== Deploying Application ==="
    
    local ssh_cmd="ssh -i ${SSH_KEY_PATH} -o StrictHostKeyChecking=no ${SSH_USER}@${SERVER_IP}"
    local remote_dir="/home/${SSH_USER}/${REPO_NAME}"
    
    log_info "Creating remote project directory..."
    ${ssh_cmd} "mkdir -p ${remote_dir}" 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Transferring project files..."
    rsync -avz --progress -e "ssh -i ${SSH_KEY_PATH} -o StrictHostKeyChecking=no" \
        --exclude='.git' \
        --exclude='node_modules' \
        --exclude='.env' \
        "${PROJECT_DIR}/" \
        "${SSH_USER}@${SERVER_IP}:${remote_dir}/" 2>&1 | tee -a "${LOG_FILE}"
    
    log_success "Files transferred successfully"
    
    log_info "Stopping existing containers..."
    ${ssh_cmd} "
        cd ${remote_dir}
        if [ '${DEPLOYMENT_TYPE}' = 'compose' ]; then
            docker-compose down 2>/dev/null || true
        else
            docker stop ${REPO_NAME} 2>/dev/null || true
            docker rm ${REPO_NAME} 2>/dev/null || true
        fi
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Building and starting containers..."
    if [ "${DEPLOYMENT_TYPE}" = "compose" ]; then
        ${ssh_cmd} "
            cd ${remote_dir}
            docker-compose build
            docker-compose up -d
        " 2>&1 | tee -a "${LOG_FILE}"
    else
        ${ssh_cmd} "
            cd ${remote_dir}
            docker build -t ${REPO_NAME}:latest .
            docker run -d --name ${REPO_NAME} -p ${APP_PORT}:${APP_PORT} ${REPO_NAME}:latest
        " 2>&1 | tee -a "${LOG_FILE}"
    fi
    
    log_info "Waiting for containers to be ready..."
    sleep 10
    
    ${ssh_cmd} "docker ps -a" 2>&1 | tee -a "${LOG_FILE}"
    
    log_success "Application deployed successfully"
}


configure_nginx() {
    log_info "=== Configuring Nginx Reverse Proxy ==="
    
    local ssh_cmd="ssh -i ${SSH_KEY_PATH} -o StrictHostKeyChecking=no ${SSH_USER}@${SERVER_IP}"
    local nginx_config="/etc/nginx/sites-available/${REPO_NAME}"
    
    log_info "Creating Nginx configuration..."
    ${ssh_cmd} "sudo tee ${nginx_config} > /dev/null << 'EOF'
server {
    listen 80;
    server_name ${SERVER_IP} _;

    location / {
        proxy_pass http://localhost:${APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection 'upgrade';
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_cache_bypass \$http_upgrade;
    }
}
EOF
" 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Enabling Nginx site..."
    ${ssh_cmd} "
        sudo ln -sf ${nginx_config} /etc/nginx/sites-enabled/${REPO_NAME}
        sudo rm -f /etc/nginx/sites-enabled/default
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Testing Nginx configuration..."
    if ! ${ssh_cmd} "sudo nginx -t" 2>&1 | tee -a "${LOG_FILE}"; then
        log_error "Nginx configuration test failed"
        exit ${EXIT_NGINX_FAILED}
    fi
    
    log_info "Reloading Nginx..."
    ${ssh_cmd} "sudo systemctl reload nginx" 2>&1 | tee -a "${LOG_FILE}"
    
    log_success "Nginx configured successfully"
}


validate_deployment() {
    log_info "=== Validating Deployment ==="
    
    local ssh_cmd="ssh -i ${SSH_KEY_PATH} -o StrictHostKeyChecking=no ${SSH_USER}@${SERVER_IP}"
    
    log_info "Checking Docker service status..."
    if ! ${ssh_cmd} "sudo systemctl is-active --quiet docker"; then
        log_error "Docker service is not running"
        exit ${EXIT_VALIDATION_FAILED}
    fi
    log_success "Docker service is running"
    
    log_info "Checking container status..."
    local container_count
    container_count=$(${ssh_cmd} "docker ps --filter 'status=running' --format '{{.Names}}' | wc -l")
    
    if [ "${container_count}" -eq 0 ]; then
        log_error "No running containers found"
        ${ssh_cmd} "docker ps -a" 2>&1 | tee -a "${LOG_FILE}"
        exit ${EXIT_VALIDATION_FAILED}
    fi
    log_success "Container(s) are running: ${container_count}"
    
    log_info "Checking Nginx status..."
    if ! ${ssh_cmd} "sudo systemctl is-active --quiet nginx"; then
        log_error "Nginx service is not running"
        exit ${EXIT_VALIDATION_FAILED}
    fi
    log_success "Nginx service is running"
    
    log_info "Testing HTTP endpoint..."
    sleep 5
    
    if ${ssh_cmd} "curl -f -s -o /dev/null -w '%{http_code}' http://localhost" 2>&1 | tee -a "${LOG_FILE}"; then
        log_success "HTTP endpoint is accessible"
    else
        log_warning "HTTP endpoint test returned non-200 status (this may be expected for some apps)"
    fi
    
    log_info "Testing external access..."
    if curl -f -s -o /dev/null -w '%{http_code}' "http://${SERVER_IP}" 2>&1 | tee -a "${LOG_FILE}"; then
        log_success "External access verified"
    else
        log_warning "External access test inconclusive (firewall rules may need adjustment)"
    fi
    
    log_success "Deployment validation completed"
}


perform_cleanup() {
    log_info "=== Performing Cleanup ==="
    
    local ssh_cmd="ssh -i ${SSH_KEY_PATH} -o StrictHostKeyChecking=no ${SSH_USER}@${SERVER_IP}"
    local remote_dir="/home/${SSH_USER}/${REPO_NAME}"
    
    log_info "Stopping and removing containers..."
    ${ssh_cmd} "
        cd ${remote_dir} 2>/dev/null || true
        if [ '${DEPLOYMENT_TYPE}' = 'compose' ]; then
            docker-compose down -v 2>/dev/null || true
        else
            docker stop ${REPO_NAME} 2>/dev/null || true
            docker rm ${REPO_NAME} 2>/dev/null || true
            docker rmi ${REPO_NAME}:latest 2>/dev/null || true
        fi
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Removing Nginx configuration..."
    ${ssh_cmd} "
        sudo rm -f /etc/nginx/sites-enabled/${REPO_NAME}
        sudo rm -f /etc/nginx/sites-available/${REPO_NAME}
        sudo systemctl reload nginx
    " 2>&1 | tee -a "${LOG_FILE}"
    
    log_info "Removing project directory..."
    ${ssh_cmd} "rm -rf ${remote_dir}" 2>&1 | tee -a "${LOG_FILE}"
    
    log_success "Cleanup completed"
}


print_banner() {
    echo "================================================================"
    echo "   Automated Docker Deployment Script v1.0.0"
    echo "================================================================"
    echo ""
}

print_summary() {
    echo ""
    log_info "=== Deployment Summary ==="
    log_info "Repository: ${GIT_REPO_URL}"
    log_info "Branch: ${GIT_BRANCH}"
    log_info "Server: ${SSH_USER}@${SERVER_IP}"
    log_info "Application Port: ${APP_PORT}"
    log_info "Deployment Type: ${DEPLOYMENT_TYPE}"
    log_info "Log File: ${LOG_FILE}"
    echo ""
    log_success "Deployment completed successfully!"
    echo ""
    log_info "Access your application at: http://${SERVER_IP}"
    echo ""
}

main() {
    print_banner
    
    while [[ $# -gt 0 ]]; do
        case $1 in
            --cleanup)
                CLEANUP_MODE=true
                shift
                ;;
            -h|--help)
                echo "Usage: $0 [OPTIONS]"
                echo ""
                echo "Options:"
                echo "  --cleanup    Remove all deployed resources"
                echo "  -h, --help   Show this help message"
                echo ""
                exit ${EXIT_SUCCESS}
                ;;
            *)
                log_error "Unknown option: $1"
                exit ${EXIT_INVALID_INPUT}
                ;;
        esac
    done
    
    if [ "${CLEANUP_MODE}" = true ]; then
        collect_parameters
        perform_cleanup
        exit ${EXIT_SUCCESS}
    fi
    
    collect_parameters
    clone_repository
    verify_docker_files
    test_ssh_connection
    setup_remote_environment
    deploy_application
    configure_nginx
    validate_deployment
    print_summary
}

main "$@"