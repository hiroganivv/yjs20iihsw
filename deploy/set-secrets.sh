#!/usr/bin/env bash
# 一次性把 frp / ProxyCat / Cloudflare Tunnel / 前端构建需要的 Secrets 写进仓库。
#
#   bash deploy/set-secrets.sh <owner/repo>
#
# 需要对该仓库有 admin 权限的 gh 登录态（gh auth status 可查）。
# 所有输入都可用同名环境变量预置，便于非交互执行，例如：
#
#   FRP_SERVER_ADDR=1.2.3.4 FRP_BIND_PORT=7023 FRP_TOKEN=xxx \
#   OOB_PORTS=61135,61134 bash deploy/set-secrets.sh owner/repo
#
# 约定：本仓库是 public，Actions Variables 会在 Settings 页面明文显示，
# 所以域名、端口、来源白名单等也一律进 Secrets；启动时会 ::add-mask::。
# 本文件不含任何真实凭据，可以随仓库分发。

set -uo pipefail
REPO="${1:-}"
if [ -z "${REPO}" ]; then
  echo "用法: bash deploy/set-secrets.sh <owner/repo>" >&2
  exit 1
fi
command -v gh >/dev/null 2>&1 || { echo "需要 gh CLI" >&2; exit 1; }

# 读取一个值：环境变量优先 → 非交互直接取默认值 → 交互输入（secret 不回显）→ 默认值
ask() {
  local var="$1" prompt="$2" secret="${3:-0}" def="${4:-}" value
  value="${!var:-}"
  if [ -n "${value}" ]; then
    # 提示信息必须走 stderr：ask 的 stdout 会被 $( ) 捕获成值
    echo "${prompt} <- 环境变量 ${var}" >&2
    printf '%s' "${value}"
    return
  fi
  # 没有终端（CI / 管道）时不要卡在 read 上：直接用默认值，空默认值表示「跳过」
  if [ ! -t 0 ]; then
    printf '%s' "${def}"
    return
  fi
  if [ "${secret}" = "1" ]; then
    read -rsp "${prompt}: " value; echo
  else
    read -rp "${prompt}${def:+ [${def}]}: " value
  fi
  [ -z "${value}" ] && value="${def}"
  printf '%s' "${value}"
}

set_secret() {
  local name="$1" value="$2"
  [ -z "${value}" ] && { echo "跳过 secret ${name}（空）"; return; }
  gh secret set "${name}" --body "${value}" --repo "${REPO}" >/dev/null 2>&1 \
    && echo "✓ secret   ${name}" || echo "✗ secret   ${name} 写入失败（检查 gh 账号权限）" >&2
}

echo "== frp（OOB 回连通道）=="
SRV=$(ask FRP_SERVER_ADDR 'frps 地址（公网 IP 或域名）' 0 '')
BIND=$(ask FRP_BIND_PORT 'frps bindPort' 1 '')
TOKEN=$(ask FRP_TOKEN 'frps auth.token' 1 '')
OOB=$(ask OOB_PORTS 'OOB 回连端口（逗号分隔，不需要填 none）' 1 '')
OOB_HOST=$(ask OOB_PUBLIC_HOST 'OOB 公网主机（留空=跟随 frps 地址）' 0 '')

echo
echo "== ProxyCat（出站代理池，面板走 Cloudflare Tunnel）=="
PCTOK=$(ask PROXYCAT_TOKEN '面板访问令牌（留空=自动生成）' 1 '')
[ -z "${PCTOK}" ] && PCTOK=$(python3 -c 'import secrets;print(secrets.token_hex(16))' 2>/dev/null || openssl rand -hex 16)
PCLOCAL=$(ask PROXYCAT_LOCAL_PORT '代理池本地端口（app 出口走它）' 0 '1080')
PCPANEL=$(ask PROXYCAT_PANEL_PORT '面板本地端口（Tunnel ingress 指向它）' 1 '5001')
PCHOST=$(ask PROXYCAT_PANEL_HOST '面板对外域名（如 pc.example.com，留空=不验证）' 0 '')

echo
echo "== Cloudflare Tunnel（Web 入口）=="
TDOM=$(ask TUNNEL_DOMAIN '后端 API 域名（如 api.example.com）' 0 '')
TTK=$(ask TUNNEL_TOKEN 'Tunnel token（留空=不修改现有值）' 1 '')

echo
echo "== 前端来源白名单（CORS）=="
ORIGINS=$(ask RUOYI_ALLOWED_ORIGINS '允许的前端来源（逗号分隔）' 0 '')

echo
echo
echo "== 基础配置（原本是 Variables，现已全量改为 Secrets）=="
REF=$(ask APP_REF '源码 ref（如 main）' 0 'main')
API_BASE=$(ask NEXT_PUBLIC_API_BASE '前端 API 基址（留空=同源）' 0 '')
SSE_BASE=$(ask NEXT_PUBLIC_SSE_BASE '前端 SSE 基址（留空=同源）' 0 '')
EVID_ON=$(ask RUOYI_EVIDENCE_HOOK_ENABLED '证据导出开关 on/off' 0 'on')
EVID_MB=$(ask RUOYI_EVIDENCE_HOOK_MAXPART_MB '证据分片大小 MB' 0 '100')

echo
echo "== 写入 ${REPO} =="
set_secret APP_REF "${REF}"
set_secret PROXYCAT_LOCAL_PORT "${PCLOCAL}"
[ -n "${PCHOST}" ] && set_secret PROXYCAT_PANEL_HOST "${PCHOST}"
[ -n "${TDOM}" ]   && set_secret TUNNEL_DOMAIN "${TDOM}"
[ -n "${ORIGINS}" ] && set_secret RUOYI_ALLOWED_ORIGINS "${ORIGINS}"
[ -n "${API_BASE}" ] && set_secret NEXT_PUBLIC_API_BASE "${API_BASE}"
set_secret NEXT_PUBLIC_SSE_BASE "${SSE_BASE}"
set_secret RUOYI_EVIDENCE_HOOK_ENABLED "${EVID_ON}"
set_secret RUOYI_EVIDENCE_HOOK_MAXPART_MB "${EVID_MB}"

set_secret FRP_SERVER_ADDR "${SRV}"
set_secret FRP_BIND_PORT "${BIND}"
set_secret FRP_TOKEN "${TOKEN}"
set_secret OOB_PORTS "${OOB}"
[ -n "${OOB_HOST}" ] && set_secret OOB_PUBLIC_HOST "${OOB_HOST}"
set_secret PROXYCAT_TOKEN "${PCTOK}"
set_secret PROXYCAT_PANEL_PORT "${PCPANEL}"
[ -n "${TTK}" ] && set_secret TUNNEL_TOKEN "${TTK}"

echo
echo "== 面板令牌（务必存进密码管理器）=="
echo "PROXYCAT_TOKEN=${PCTOK}"
echo
echo "完成。核对：gh secret list -R ${REPO}（secret 只列名字，不显示值）；gh variable list -R ${REPO} 应为空。"
echo "改完 Secret 必须重新触发一次 ruoyi-app-deploy 才会生效。"
