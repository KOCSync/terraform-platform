#!/bin/sh
# Tạo role + database cho từng mục trong databases.yaml nếu chưa có.
# Chạy lại bao nhiêu lần cũng được: cái nào đã tồn tại thì bỏ qua,
# password của role luôn được đồng bộ theo nơi lưu password.
#
# Nơi lưu password (PASSWORD_STORE):
#   k8s   (mặc định — chạy trong Job của chart database/):
#         - password random, sinh lần đầu rồi lưu ở Secret $SOURCE_SECRET (namespace của Job),
#           các lần sau dùng lại. Không ai cần biết/tạo tay password.
#         - mục có `service` → ghi Secret $CREDENTIALS_SECRET (DB_URL, DB_USERNAME, DB_PASSWORD, ...)
#           vào namespace <ENV>-<service> để workload envFrom.
#   files (CI / chạy local): đọc password từ $SECRETS_DIR/<name>.
#
# Env bắt buộc: ENV, PGHOST, PGUSER, PGPASSWORD (tài khoản admin Postgres).
set -eu

: "${ENV:?}" "${PGHOST:?}" "${PGUSER:?}" "${PGPASSWORD:?}"
export PGPORT=${PGPORT:-5432}
export PGDATABASE=${PGDATABASE:-postgres}
CONFIG=${CONFIG:-/config/databases.yaml}
PASSWORD_STORE=${PASSWORD_STORE:-k8s}
SECRETS_DIR=${SECRETS_DIR:-/secrets/db-passwords}
SOURCE_SECRET=${SOURCE_SECRET:-db-passwords}
CREDENTIALS_SECRET=${CREDENTIALS_SECRET:-db-credentials}

fail() { echo "$*" >&2; exit 1; }

names=$(yq '.databases[].name' "$CONFIG")
[ -n "$names" ] || fail "databases.yaml không có database nào"

# Trùng lặp trong databases.yaml:
#   - cùng name, cùng service (khai báo lặp)  → bỏ qua bản lặp, chỉ cảnh báo
#   - cùng name, khác service                  → dừng (không biết ghi db-credentials cho service nào)
#   - 1 service gắn với nhiều name             → dừng (2 database tranh nhau 1 Secret db-credentials)
# Kiểm tra ký tự của name TRƯỚC khi đưa vào biểu thức yq / SQL bên dưới.
for name in $names; do
  case "$name" in
    [!a-z]* | *[!a-z0-9_]*) fail "Tên không hợp lệ: $name" ;;
  esac
done
for d in $(printf '%s\n' $names | sort | uniq -d); do
  n=$(yq "[.databases[] | select(.name == \"$d\") | .service // \"\"] | unique | length" "$CONFIG")
  [ "$n" = 1 ] || fail "Tên $d khai báo nhiều lần với service khác nhau"
  echo "cảnh báo: $d khai báo lặp trong databases.yaml — bỏ qua bản lặp" >&2
done
names=$(printf '%s\n' $names | awk '!seen[$0]++')

dup_service=$(yq '[.databases[] | select(.service) | {"n": .name, "s": .service}] | unique_by(.n) | .[].s' "$CONFIG" \
  | sort | uniq -d)
[ -z "$dup_service" ] || fail "service gắn với nhiều database: $dup_service"

service_of() { yq "[.databases[] | select(.name == \"$1\") | .service // \"\"] | .[0]" "$CONFIG"; }

for name in $names; do
  case "$name" in
    [!a-z]* | *[!a-z0-9_]*) fail "Tên không hợp lệ: $name" ;;
  esac
  case "$(service_of "$name")" in
    "") ;;
    [!a-z]* | *[!a-z0-9-]*) fail "service không hợp lệ cho $name: $(service_of "$name")" ;;
  esac
  if [ "$PASSWORD_STORE" = files ]; then
    [ -s "$SECRETS_DIR/$name" ] || fail "Thiếu password cho $name ($SECRETS_DIR/$name)"
  fi
done

# ---------------------------------------------------------------------------
# Kubernetes API (curl + token ServiceAccount, không cần kubectl)
# ---------------------------------------------------------------------------
case "$PASSWORD_STORE" in
  files) ;;
  k8s)
    SA_DIR=/var/run/secrets/kubernetes.io/serviceaccount
    [ -f "$SA_DIR/token" ] || fail "Không thấy token ServiceAccount — chạy ngoài cluster thì đặt PASSWORD_STORE=files"
    API="https://${KUBERNETES_SERVICE_HOST:?}:${KUBERNETES_SERVICE_PORT:-443}"
    NAMESPACE=$(cat "$SA_DIR/namespace")
    # Không dùng trap EXIT để xoá: container của Job là tạm, và trap có thể chạy cả trong $(...)
    TMP=$(mktemp -d)
    # Header đọc từ file để token không nằm trên argv của curl
    printf 'Authorization: Bearer %s\n' "$(cat "$SA_DIR/token")" > "$TMP/auth"
    ;;
  *) fail "PASSWORD_STORE phải là k8s hoặc files" ;;
esac

# kube METHOD PATH [CONTENT_TYPE] — có CONTENT_TYPE thì body đọc từ stdin
# (password không lộ qua argv). Response ghi vào $TMP/resp, in ra HTTP status.
kube() {
  if [ $# -ge 3 ]; then
    set -- -X "$1" -H "Content-Type: $3" --data-binary @- "$API$2"
  else
    set -- -X "$1" "$API$2"
  fi
  curl -sS -o "$TMP/resp" -w '%{http_code}' --cacert "$SA_DIR/ca.crt" -H "@$TMP/auth" "$@"
}

# check CODE MÔ_TẢ — dừng nếu HTTP status không phải 2xx
check() {
  case "$1" in
    2??) ;;
    *) fail "K8s API ($2) → HTTP $1: $(cat "$TMP/resp")" ;;
  esac
}

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

gen_password() { head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32; }

# Đọc Secret nguồn 1 lần; chưa có thì coi như rỗng (tạo khi lưu password đầu tiên).
if [ "$PASSWORD_STORE" = k8s ]; then
  code=$(kube GET "/api/v1/namespaces/$NAMESPACE/secrets/$SOURCE_SECRET")
  case "$code" in
    200) cp "$TMP/resp" "$TMP/source.json" ;;
    404) echo '{}' > "$TMP/source.json" ;;
    *) check "$code" "đọc Secret $NAMESPACE/$SOURCE_SECRET" ;;
  esac
fi

# Lưu password của <name> vào Secret nguồn (merge, không đụng key khác).
store_password() {
  data="\"$1\":\"$(b64 "$2")\""
  code=$(printf '{"data":{%s}}' "$data" \
    | kube PATCH "/api/v1/namespaces/$NAMESPACE/secrets/$SOURCE_SECRET" application/merge-patch+json)
  if [ "$code" = 404 ]; then
    code=$(printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"%s"},"type":"Opaque","data":{%s}}' \
        "$SOURCE_SECRET" "$data" \
      | kube POST "/api/v1/namespaces/$NAMESPACE/secrets" application/json)
  fi
  check "$code" "lưu password $1 vào $NAMESPACE/$SOURCE_SECRET"
}

# In password của <name>. k8s: lấy từ Secret nguồn; chưa có thì sinh mới và
# lưu lại TRƯỚC khi đặt cho role (lỗi giữa chừng cũng không mất password).
password_for() {
  if [ "$PASSWORD_STORE" = files ]; then
    cat "$SECRETS_DIR/$1"
    return
  fi
  pw=$(yq -p json -oy ".data.$1 // \"\"" "$TMP/source.json" | base64 -d)
  if [ -z "$pw" ]; then
    pw=$(gen_password)
    [ ${#pw} -eq 32 ] || fail "Sinh password thất bại"
    store_password "$1" "$pw"
    echo "password $1: đã sinh mới" >&2
  fi
  printf '%s' "$pw"
}

# Ghi Secret kết nối DB vào namespace của service (server-side apply: tạo hoặc cập nhật).
publish_credentials() {
  service=$1 db=$2 pw=$3
  ns="$ENV-$service"

  code=$(kube GET "/api/v1/namespaces/$ns")
  if [ "$code" = 404 ]; then
    # Namespace thường do ArgoCD (CreateNamespace=true) tạo; tạo trước để ghi được Secret.
    code=$(printf '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"%s"}}' "$ns" \
      | kube POST /api/v1/namespaces application/json)
    [ "$code" != 409 ] || code=201
  fi
  check "$code" "namespace $ns"

  url="jdbc:postgresql://$PGHOST:$PGPORT/$db"
  code=$(cat <<EOF | kube PATCH "/api/v1/namespaces/$ns/secrets/$CREDENTIALS_SECRET?fieldManager=terraform-platform&force=true" application/apply-patch+yaml
{"apiVersion":"v1","kind":"Secret","type":"Opaque",
 "metadata":{"name":"$CREDENTIALS_SECRET","labels":{"app.kubernetes.io/managed-by":"terraform-platform"}},
 "data":{"DB_HOST":"$(b64 "$PGHOST")","DB_PORT":"$(b64 "$PGPORT")","DB_NAME":"$(b64 "$db")",
         "DB_URL":"$(b64 "$url")","DB_USERNAME":"$(b64 "$db")","DB_PASSWORD":"$(b64 "$pw")"}}
EOF
)
  check "$code" "ghi Secret $ns/$CREDENTIALS_SECRET"
  echo "secret   $ns/$CREDENTIALS_SECRET: đã cập nhật"
}

ERR=$(mktemp)

for name in $names; do
  db="${name}_${ENV}"
  pw=$(password_for "$name")

  if [ "$(psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$db'")" = 1 ]; then
    psql -q -v ON_ERROR_STOP=1 -v role="$db" -v pw="$pw" <<'SQL'
ALTER ROLE :"role" WITH LOGIN PASSWORD :'pw';
SQL
    echo "role     $db: đã có"
  else
    # Job khác vừa tạo cùng lúc (giữa SELECT và CREATE) → lỗi "already exists": coi như đã có
    if psql -q -v ON_ERROR_STOP=1 -v role="$db" -v pw="$pw" 2>"$ERR" <<'SQL'
CREATE ROLE :"role" WITH LOGIN PASSWORD :'pw';
SQL
    then
      echo "role     $db: đã tạo"
    elif grep -q 'already exists' "$ERR"; then
      psql -q -v ON_ERROR_STOP=1 -v role="$db" -v pw="$pw" <<'SQL'
ALTER ROLE :"role" WITH LOGIN PASSWORD :'pw';
SQL
      echo "role     $db: đã có (vừa được tạo đồng thời)"
    else
      cat "$ERR" >&2; fail "Tạo role $db thất bại"
    fi
  fi

  if [ "$(psql -tAc "SELECT 1 FROM pg_database WHERE datname = '$db'")" = 1 ]; then
    owner=$(psql -tAc "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '$db'")
    if [ "$owner" = "$db" ]; then
      echo "database $db: đã có"
    # Database có sẵn nhưng owner khác (vd tạo tay) → thử chuyển owner để role của service dùng được
    elif psql -q -v ON_ERROR_STOP=1 -v db="$db" 2>"$ERR" <<'SQL'
ALTER DATABASE :"db" OWNER TO :"db";
SQL
    then
      echo "database $db: đã có (đổi owner $owner → $db)"
    else
      echo "cảnh báo: database $db thuộc owner $owner, không đổi được ($(cat "$ERR")) — role $db có thể thiếu quyền" >&2
    fi
  elif psql -q -v ON_ERROR_STOP=1 -v db="$db" 2>"$ERR" <<'SQL'
CREATE DATABASE :"db" OWNER :"db";
SQL
  then
    psql -q -v ON_ERROR_STOP=1 -v db="$db" <<'SQL'
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
SQL
    echo "database $db: đã tạo"
  elif grep -q 'already exists' "$ERR"; then
    echo "database $db: đã có (vừa được tạo đồng thời)"
  else
    cat "$ERR" >&2; fail "Tạo database $db thất bại"
  fi

  service=$(service_of "$name")
  if [ "$PASSWORD_STORE" = k8s ] && [ -n "$service" ]; then
    publish_credentials "$service" "$db" "$pw"
  fi
done
