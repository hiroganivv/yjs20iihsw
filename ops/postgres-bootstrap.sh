#!/usr/bin/env bash
# 在 VPS 上用 Docker 起一个「只服务本项目」的 PostgreSQL 16：强制 TLS、scram 口令、
# 只给应用一个非超级用户。幂等：重复执行只会校正配置，不会重建数据。
#
#   sudo DB_PASSWORD='强口令' bash ops/postgres-bootstrap.sh
#
# 可选环境变量：
#   DB_PORT=5432          对外端口（建议改成一个不常见的，比如 55432）
#   DB_NAME=ruoyi         库名
#   DB_USER=ruoyi         应用账号（非超级用户）
#   DATA_DIR=/var/lib/ruoyi-pg
#   MAX_CONNS=200         PostgreSQL max_connections（应用侧池上限是 32）
#   LISTEN_ADDR=0.0.0.0   监听地址；只想本机访问就填 127.0.0.1
#
# 注意：GitHub Actions 的出口 IP 是动态的，所以没法用 IP 白名单。这里靠
# 「只允许 TLS + 强口令 + 应用账号 CONNECTION LIMIT」兜底，公网端口一旦暴露，
# 建议再配 fail2ban 盯 Postgres 认证失败日志。

set -euo pipefail

DB_PORT="${DB_PORT:-5432}"
DB_NAME="${DB_NAME:-ruoyi}"
DB_USER="${DB_USER:-ruoyi}"
DATA_DIR="${DATA_DIR:-/var/lib/ruoyi-pg}"
MAX_CONNS="${MAX_CONNS:-200}"
LISTEN_ADDR="${LISTEN_ADDR:-0.0.0.0}"
CONTAINER="${CONTAINER:-ruoyi-pg}"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m!!\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "需要 root：sudo DB_PASSWORD='...' bash $0"
[ -n "${DB_PASSWORD:-}" ] || die "必须提供 DB_PASSWORD（应用账号口令）"
case "${DB_PORT}" in ''|*[!0-9]*) die "DB_PORT 必须是数字" ;; esac

# ---------- 1. Docker ----------
if ! command -v docker >/dev/null 2>&1; then
  log "未检测到 Docker，安装中"
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker >/dev/null 2>&1 || true
docker info >/dev/null 2>&1 || die "Docker 未运行"

# ---------- 2. 目录与证书 ----------
mkdir -p "${DATA_DIR}/certs"
chmod 700 "${DATA_DIR}"
if [ ! -f "${DATA_DIR}/admin.password" ]; then
  openssl rand -hex 24 > "${DATA_DIR}/admin.password"
  chmod 600 "${DATA_DIR}/admin.password"
fi
ADMIN_PW="$(cat "${DATA_DIR}/admin.password")"

if [ ! -f "${DATA_DIR}/certs/server.crt" ] || [ ! -f "${DATA_DIR}/certs/server.key" ]; then
  log "生成自签证书（10 年）"
  openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
    -subj "/CN=${CONTAINER}-db" \
    -keyout "${DATA_DIR}/certs/server.key" \
    -out "${DATA_DIR}/certs/server.crt" >/dev/null 2>&1
fi
# 容器内 postgres 是 uid 999，证书必须它能读
chown -R 999:999 "${DATA_DIR}/certs"
chmod 600 "${DATA_DIR}/certs/server.key"
chmod 644 "${DATA_DIR}/certs/server.crt"

# ---------- 3. pg_hba：只放行 TLS ----------
cat > "${DATA_DIR}/pg_hba.conf" <<'HBA'
# 容器内本地 socket 免密（只用于 docker exec 进来的运维操作）
local   all   all                    trust
# 公网只接受 TLS + scram 口令
hostssl all   all   0.0.0.0/0        scram-sha-256
hostssl all   all   ::/0             scram-sha-256
# 明文连接一律拒绝
host    all   all   0.0.0.0/0        reject
host    all   all   ::/0             reject
HBA
chmod 600 "${DATA_DIR}/pg_hba.conf"

# ---------- 4. 容器 ----------
if docker ps -a --format '{{.Names}}' | grep -qx "${CONTAINER}"; then
  log "容器 ${CONTAINER} 已存在，按当前参数重启"
  docker rm -f "${CONTAINER}" >/dev/null
fi

log "启动 PostgreSQL 16（端口 ${DB_PORT}，max_connections=${MAX_CONNS}）"
docker run -d --name "${CONTAINER}" \
  --restart unless-stopped \
  -e POSTGRES_USER=postgres \
  -e POSTGRES_PASSWORD="${ADMIN_PW}" \
  -e POSTGRES_DB=postgres \
  -v "${DATA_DIR}:/var/lib/postgresql/data" \
  -v "${DATA_DIR}/certs:/certs:ro" \
  -v "${DATA_DIR}/pg_hba.conf:/etc/pg_hba.conf:ro" \
  -p "${LISTEN_ADDR}:${DB_PORT}:5432" \
  postgres:16 \
  -c ssl=on \
  -c ssl_cert_file=/certs/server.crt \
  -c ssl_key_file=/certs/server.key \
  -c hba_file=/etc/pg_hba.conf \
  -c max_connections="${MAX_CONNS}" \
  -c shared_buffers=512MB \
  -c effective_cache_size=1536MB \
  -c work_mem=8MB >/dev/null

log "等待就绪"
ready=0
for i in $(seq 1 60); do
  if docker exec "${CONTAINER}" pg_isready -U postgres >/dev/null 2>&1; then ready=1; break; fi
  sleep 2
done
if [ "${ready}" -ne 1 ]; then
  docker logs --tail 40 "${CONTAINER}" || true
  die "PostgreSQL 未就绪"
fi

# ---------- 5. 应用账号与库 ----------
log "创建/校正应用账号 ${DB_USER} 与库 ${DB_NAME}"
docker exec -i "${CONTAINER}" psql -U postgres -v ON_ERROR_STOP=1 <<SQL >/dev/null
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${DB_USER}') THEN
    CREATE ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASSWORD}' CONNECTION LIMIT 40;
  ELSE
    ALTER ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASSWORD}' CONNECTION LIMIT 40;
  END IF;
END
\$\$;
SELECT 'CREATE DATABASE ${DB_NAME} OWNER ${DB_USER}'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${DB_NAME}')\gexec
SQL

# PG15+ 的 public schema 默认不给 PUBLIC 建表权限，应用启动时要 Exec schema.sql
docker exec -i "${CONTAINER}" psql -U postgres -d "${DB_NAME}" -v ON_ERROR_STOP=1 <<SQL >/dev/null
ALTER SCHEMA public OWNER TO ${DB_USER};
GRANT ALL ON SCHEMA public TO ${DB_USER};
SQL

# ---------- 6. 自检 ----------
log "自检：走 TLS 连一次"
if docker run --rm --network host -e PGPASSWORD="${DB_PASSWORD}" postgres:16 \
     psql "postgres://${DB_USER}@127.0.0.1:${DB_PORT}/${DB_NAME}?sslmode=require" \
     -Atc "select 'tls_ok', current_user, current_database()" 2>/dev/null | grep -q tls_ok; then
  log "TLS 连接正常"
else
  die "TLS 自检失败，看日志：docker logs --tail 50 ${CONTAINER}"
fi

PUBIP="$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || echo '<VPS公网IP>')"
cat <<EOF

────────────────────────────────────────────────────────────
库已就绪。把下面这串设成仓库 secret NEW_PG_DSN（先迁数据）：

postgres://${DB_USER}:${DB_PASSWORD}@${PUBIP}:${DB_PORT}/${DB_NAME}?sslmode=require

  · 管理员口令在 ${DATA_DIR}/admin.password（仅本机可读）
  · 数据目录 ${DATA_DIR}
  · 容器名 ${CONTAINER}，日志 docker logs -f ${CONTAINER}
  · 应用启动时会自己建表（db/schema.sql 幂等），不需要手工导入结构
  · 记得放行防火墙：ufw allow ${DB_PORT}/tcp（或用云厂商安全组）
────────────────────────────────────────────────────────────
EOF
