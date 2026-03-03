#!/bin/bash
set -e

# =============================================================================
#  DEPLOY OFFICIAL REQUEST TRACKER (RT) 6.0.0 WITH DOCKER
# =============================================================================
# This script installs and configures RT using a custom Docker image.
# It handles:
#   - Building a correct nginx configuration (no try_files, SCRIPT_NAME="")
#   - Removing static .html files that conflict with Mason processing
#   - Initialising the PostgreSQL database
#   - Inserting core RT data (creates the 'root' user with password 'password')
#   - Setting the correct hostname to avoid CSRF warnings
#   - Optional interactive password change after installation
#
# Requirements:
#   - Docker (version 20.10+) and Docker Compose plugin installed
#   - curl (for health checks)
#   - At least 4 GB of free disk space and 2 GB of RAM
#
# Usage:
#   chmod +x deploy-rt-official.sh
#   ./deploy-rt-official.sh
#
# After successful installation, access RT at http://localhost:8085
# Default login: root / password  (CHANGE IT IMMEDIATELY!)
# =============================================================================

# Colours for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ------------------------------------------------------------
#  Configuration – change these variables if needed
# ------------------------------------------------------------
INSTALL_DIR="$HOME/rt-official"          # Where all files will be placed
HOST_PORT="8085"                          # Port on your local machine
DB_PASSWORD="rtpass"                      # Password for PostgreSQL
RT_ORG="MyOrganization"                   # Your organization name
RT_VERSION="6.0.0"                        # RT version to install
POSTGRES_VERSION="13"                      # PostgreSQL version

# ------------------------------------------------------------
#  Check prerequisites
# ------------------------------------------------------------
info "Checking prerequisites..."
command -v docker >/dev/null 2>&1 || error "Docker not found. Please install Docker."
docker compose version >/dev/null 2>&1 || error "Docker Compose plugin not found. Please install docker-compose-plugin."
command -v curl >/dev/null 2>&1 || warn "curl is not installed. Health checks may fail."

# ------------------------------------------------------------
#  Create installation directory
# ------------------------------------------------------------
info "Installing official RT in $INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
cd "$INSTALL_DIR"

# ------------------------------------------------------------
#  Create Dockerfile
# ------------------------------------------------------------
info "Creating Dockerfile..."
cat > Dockerfile <<EOF
# Multi-stage Dockerfile for Request Tracker (RT)
FROM perl:5.38-bookworm AS builder

RUN apt-get update && apt-get install -y \
    build-essential libssl-dev libexpat1-dev libpq-dev libmariadb-dev-compat libmariadb-dev \
    graphviz chromium spawn-fcgi nginx \
    && rm -rf /var/lib/apt/lists/*

ENV RT_VERSION=${RT_VERSION} RT_DIR=/opt/rt6

WORKDIR /usr/src
RUN curl -L https://download.bestpractical.com/pub/rt/release/rt-\${RT_VERSION}.tar.gz | tar xz
WORKDIR /usr/src/rt-\${RT_VERSION}

RUN ./configure \
    --prefix=\${RT_DIR} \
    --with-web-user=www-data \
    --with-web-group=www-data \
    --with-db-type=Pg

ENV PERL_MM_USE_DEFAULT=1 \
    PERL_EXTUTILS_AUTOINSTALL=--defaultdeps

RUN (echo y; echo o conf prerequisites_policy follow; echo o conf commit) | cpan

RUN make fixdeps
RUN make install

FROM perl:5.38-slim-bookworm
COPY --from=builder /opt/rt6 /opt/rt6
COPY --from=builder /usr/local/lib/perl5 /usr/local/lib/perl5

RUN apt-get update && apt-get install -y \
    nginx spawn-fcgi libfcgi-perl libssl-dev ca-certificates libpq5 \
    && rm -rf /var/lib/apt/lists/*

# Copy corrected nginx config (without try_files)
COPY nginx-rt.conf /etc/nginx/conf.d/rt.conf
RUN rm /etc/nginx/sites-enabled/default

# Remove all static .html files that are Mason components
RUN find /opt/rt6/share/html -name "*.html" -type f -delete

COPY docker-entrypoint.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

EXPOSE 80
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["nginx", "-g", "daemon off;"]
EOF

# ------------------------------------------------------------
#  Create corrected nginx configuration
# ------------------------------------------------------------
info "Creating nginx configuration (no try_files, SCRIPT_NAME=\"\")..."
cat > nginx-rt.conf <<'EOF'
server {
    listen 80;
    server_name _;

    root /opt/rt6/share/html;
    access_log /dev/stdout;
    error_log /dev/stderr;

    location / {
        include fastcgi_params;
        fastcgi_param SCRIPT_NAME "";
        fastcgi_param PATH_INFO $uri;
        fastcgi_pass unix:/var/run/rt-fcgi.sock;
    }

    location /static/ {
        alias /opt/rt6/share/static/;
        expires max;
    }
}
EOF

# ------------------------------------------------------------
#  Create entrypoint script
# ------------------------------------------------------------
info "Creating entrypoint script..."
cat > docker-entrypoint.sh <<'EOF'
#!/bin/bash
set -e

# Generate RT_SiteConfig.pm from environment variables
cat > /opt/rt6/etc/RT_SiteConfig.pm <<INNER
# RT Site Configuration

Set(\$DatabaseType, '${RT_DATABASE_TYPE:-Pg}');
Set(\$DatabaseHost, '${RT_DATABASE_HOST}');
Set(\$DatabasePort, ${RT_DATABASE_PORT:-5432});
Set(\$DatabaseName, '${RT_DATABASE_NAME}');
Set(\$DatabaseUser, '${RT_DATABASE_USER}');
Set(\$DatabasePassword, '${RT_DATABASE_PASSWORD}');

Set(\$WebDomain, '${RT_WEB_DOMAIN}');
Set(\$WebPort, ${RT_WEB_PORT:-80});
Set(\$WebBaseURL, '${RT_WEB_BASE_URL}');
Set(\$WebURL, '${RT_WEB_BASE_URL}');

Set(\$Organization, '${RT_ORGANIZATION}');

Set(\$WebSecureCookies, 0);
Set(\$WebHttpOnlyCookies, 1);
Set(\$Timezone, '${RT_TIMEZONE:-UTC}');

1;
INNER

# Start FastCGI process manager
spawn-fcgi -s /var/run/rt-fcgi.sock -M 0666 -- /opt/rt6/sbin/rt-server.fcgi

exec "$@"
EOF
chmod +x docker-entrypoint.sh

# ------------------------------------------------------------
#  Create docker-compose.yml
# ------------------------------------------------------------
info "Creating docker-compose.yml..."
cat > docker-compose.yml <<EOF
services:
  postgres:
    image: postgres:${POSTGRES_VERSION}
    container_name: rt-official-db
    restart: unless-stopped
    environment:
      POSTGRES_DB: rt
      POSTGRES_USER: rt_user
      POSTGRES_PASSWORD: ${DB_PASSWORD}
    volumes:
      - rt-official-db-data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U rt_user"]
      interval: 10s
      timeout: 5s
      retries: 5

  rt:
    build: .
    image: rt-official:latest
    container_name: rt-official
    restart: unless-stopped
    ports:
      - "${HOST_PORT}:80"
    environment:
      RT_DATABASE_TYPE: Pg
      RT_DATABASE_HOST: postgres
      RT_DATABASE_PORT: 5432
      RT_DATABASE_NAME: rt
      RT_DATABASE_USER: rt_user
      RT_DATABASE_PASSWORD: ${DB_PASSWORD}
      RT_WEB_DOMAIN: localhost
      RT_WEB_PORT: ${HOST_PORT}
      RT_WEB_BASE_URL: http://localhost:${HOST_PORT}
      RT_ORGANIZATION: ${RT_ORG}
      RT_TIMEZONE: UTC
    depends_on:
      postgres:
        condition: service_healthy

volumes:
  rt-official-db-data:
EOF

# ------------------------------------------------------------
#  Build Docker image
# ------------------------------------------------------------
info "Building Docker image (this may take 5-10 minutes)..."
docker compose build

# ------------------------------------------------------------
#  Start PostgreSQL container
# ------------------------------------------------------------
info "Starting PostgreSQL container..."
docker compose up -d postgres

# Wait for PostgreSQL to be healthy
info "Waiting for PostgreSQL to be ready..."
sleep 5
docker compose exec -T postgres pg_isready -U rt_user || {
    for i in {1..10}; do
        echo "  waiting... ($i/10)"
        sleep 2
        docker compose exec -T postgres pg_isready -U rt_user && break
    done
}

# ------------------------------------------------------------
#  Initialize database schema
# ------------------------------------------------------------
info "Initializing RT database schema..."
docker compose run --rm rt /opt/rt6/sbin/rt-setup-database --action init --skip-create

# ------------------------------------------------------------
#  Insert core data (creates root user with default password)
# ------------------------------------------------------------
info "Inserting core data (creates 'root' user with password 'password')..."
docker compose run --rm rt /opt/rt6/sbin/rt-setup-database --action insert --datafile /opt/rt6/etc/initialdata --skip-create

# ------------------------------------------------------------
#  Start RT service
# ------------------------------------------------------------
info "Starting RT service..."
docker compose up -d rt

# ------------------------------------------------------------
#  Wait for RT to be ready
# ------------------------------------------------------------
info "Waiting for RT to be ready..."
sleep 5
for i in {1..10}; do
    if curl -s "http://localhost:${HOST_PORT}" >/dev/null; then
        info "RT is now accessible!"
        break
    fi
    echo "  waiting... ($i/10)"
    sleep 3
done

# ------------------------------------------------------------
#  Final output and report
# ------------------------------------------------------------
echo ""
echo "========================================================================="
echo "  🎉  OFFICIAL REQUEST TRACKER (RT) DEPLOYMENT COMPLETE  🎉"
echo "========================================================================="
echo ""
echo "  RT Version:        ${RT_VERSION}"
echo "  PostgreSQL:        ${POSTGRES_VERSION}"
echo "  Access URL:        http://localhost:${HOST_PORT}"
echo "  Default login:     root / password"
echo ""
echo "  Installation directory: ${INSTALL_DIR}"
echo ""
echo "  Useful commands:"
echo "    View logs:       docker compose -f ${INSTALL_DIR}/docker-compose.yml logs -f"
echo "    Stop RT:         docker compose -f ${INSTALL_DIR}/docker-compose.yml down"
echo "    Start again:     docker compose -f ${INSTALL_DIR}/docker-compose.yml up -d"
echo ""
echo "  ⚠️  IMPORTANT: Change the root password immediately after first login!"
echo "     Go to Admin → Users → root and set a strong password."
echo ""
echo "  🔧 If you need to restore the original RT web files (e.g., after accidental deletion),"
echo "     a restoration script has been created at: ${INSTALL_DIR}/restore-rt-files.sh"
echo "     Run it with: sudo bash ${INSTALL_DIR}/restore-rt-files.sh"
echo ""
echo "========================================================================="

# ------------------------------------------------------------
#  Create a restoration script (in case files are accidentally deleted)
# ------------------------------------------------------------
cat > restore-rt-files.sh <<'EOF'
#!/bin/bash
# Script to restore all RT Mason templates from the official source tarball
set -e

echo "Entering RT container..."
docker exec -it rt-official bash -c '
  set -e
  echo "Downloading RT 6.0.0 source..."
  cd /tmp
  curl -L https://download.bestpractical.com/pub/rt/release/rt-6.0.0.tar.gz | tar xz
  echo "Restoring all RT Mason templates..."
  cp -r /tmp/rt-6.0.0/share/html/* /opt/rt6/share/html/
  echo "Fixing permissions..."
  chown -R www-data:www-data /opt/rt6/share/html
  echo "Cleanup..."
  rm -rf /tmp/rt-6.0.0
  echo "RT files restored successfully."
'
echo "Restarting container..."
docker restart rt-official
echo "Done. RT web files fully reinstalled."
EOF
chmod +x restore-rt-files.sh

# ------------------------------------------------------------
#  Optional: prompt to set a new root password
# ------------------------------------------------------------
read -p "Do you want to set a new root password now? (y/n): " -n 1 -r
echo
if [[ $REPLY =~ ^[Yy]$ ]]; then
    docker exec -it rt-official /opt/rt6/sbin/rt-passwd root
fi

info "All done. Enjoy your RT instance!"