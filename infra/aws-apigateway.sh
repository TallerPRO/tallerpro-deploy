#!/usr/bin/env bash
# Crea o actualiza AWS API Gateway (HTTP API) delante del backend de la EC2.
#
#   bash infra/aws-apigateway.sh            crea/actualiza y prueba 401 + CORS
#   bash infra/aws-apigateway.sh --borrar   elimina el API
#
# Flujo: front (MSAL) -> AWS API Gateway -> nginx EC2 -> api-gateway Spring -> BFF -> microservicio
#
# - Authorizer JWT: valida firma (JWKS de Entra), vigencia, issuer (tenant) y audience (App 2 · API)
#   y exige el scope TallerPro.Access. Token ausente o invalido -> 401 sin tocar la EC2;
#   token valido sin el scope -> 403. El 403 por rol lo deciden el BFF y cada microservicio.
# - Una ruta por endpoint del backend (lista RUTAS), todas con el authorizer. Lo que no esta en la
#   lista responde 404 en AWS.
# - CORS solo para el front en Azure (FRONT_URL), con los metodos y headers que usa.
# - Throttling por defecto del stage: rafaga 100, 50 req/s.
#
# Idempotente: reutiliza el API "tallerpro-api" si existe, crea las rutas que falten y elimina las
# que ya no estan en la lista. Lee el tenant y el client id de la API desde Backend/.env.
source "$(dirname "$0")/comun.sh"
aws_ok
requiere_servidor
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-1}"

NOMBRE_API=tallerpro-api
NOMBRE_AUTH=entra-jwt
SCOPE=TallerPro.Access

# ---------- Endpoints del backend expuestos (uno por ruta) ----------
RUTAS=$(cat <<'EOF'
POST /api/v1/ordenes
GET /api/v1/ordenes
GET /api/v1/ordenes/{id}
GET /api/v1/ordenes/{id}/clientes/{clienteId}
POST /api/v1/ordenes/{id}/asignacion
POST /api/v1/ordenes/{id}/diagnostico
POST /api/v1/ordenes/{id}/reparacion
POST /api/v1/ordenes/{id}/lista-retiro
POST /api/v1/ordenes/{id}/entrega
POST /api/v1/ordenes/{id}/anulacion
GET /api/bff/ordenes/{id}/detalle
GET /api/v1/servicios
GET /api/v1/servicios/{id}
POST /api/v1/servicios
PUT /api/v1/servicios/{id}
DELETE /api/v1/servicios/{id}
GET /api/v1/talleres/{tallerId}/bahias
GET /api/v1/talleres/{tallerId}/bahias/resumen
GET /api/v1/talleres/{tallerId}/bahias/{bahiaId}
GET /api/v1/talleres/{tallerId}/bahias/{bahiaId}/disponibilidad
POST /api/v1/talleres/{tallerId}/bahias
PUT /api/v1/talleres/{tallerId}/bahias/{bahiaId}
DELETE /api/v1/talleres/{tallerId}/bahias/{bahiaId}
POST /api/v1/talleres/{tallerId}/bahias/{bahiaId}/reserva
POST /api/v1/talleres/{tallerId}/bahias/{bahiaId}/ocupacion
POST /api/v1/talleres/{tallerId}/bahias/{bahiaId}/liberacion
GET /api/v1/talleres/{tallerId}/mecanicos
GET /api/v1/talleres/{tallerId}/mecanicos/{mecanicoId}
POST /api/v1/talleres/{tallerId}/mecanicos
PUT /api/v1/talleres/{tallerId}/mecanicos/{mecanicoId}
DELETE /api/v1/talleres/{tallerId}/mecanicos/{mecanicoId}
GET /api/v1/talleres/{tallerId}/repuestos
GET /api/v1/talleres/{tallerId}/repuestos/{repuestoId}
POST /api/v1/talleres/{tallerId}/repuestos
PUT /api/v1/talleres/{tallerId}/repuestos/{repuestoId}
DELETE /api/v1/talleres/{tallerId}/repuestos/{repuestoId}
POST /api/v1/talleres/{tallerId}/repuestos/{repuestoId}/stock/incremento
POST /api/v1/talleres/{tallerId}/repuestos/{repuestoId}/stock/decremento
GET /api/v1/talleres/{tallerId}/repuestos/{repuestoId}/stock/movimientos
GET /api/report/kpis
GET /api/report/kpis/orders-per-hour
GET /api/report/kpis/dwell-time
GET /api/report/kpis/active-orders
GET /api/audit/timeline
GET /api/audit/orders/{orderId}/timeline
GET /api/v1/admin/kafka/cluster
GET /api/v1/admin/kafka/topics
POST /api/v1/admin/kafka/topics
GET /api/v1/admin/kafka/topics/{name}
DELETE /api/v1/admin/kafka/topics/{name}
PATCH /api/v1/admin/kafka/topics/{name}/configs
POST /api/v1/admin/kafka/topics/{name}/partitions
GET /api/v1/admin/kafka/consumer-groups
GET /api/v1/admin/kafka/consumer-groups/{groupId}
DELETE /api/v1/admin/kafka/consumer-groups/{groupId}
POST /api/v1/admin/kafka/consumer-groups/{groupId}/reset-offsets
GET /api/v1/admin/rabbit/cluster
GET /api/v1/admin/rabbit/queues
POST /api/v1/admin/rabbit/queues
DELETE /api/v1/admin/rabbit/queues/{name}
GET /api/v1/admin/rabbit/exchanges
POST /api/v1/admin/rabbit/exchanges
DELETE /api/v1/admin/rabbit/exchanges/{name}
GET /api/v1/admin/rabbit/bindings
POST /api/v1/admin/rabbit/bindings
DELETE /api/v1/admin/rabbit/bindings
POST /api/v1/admin/rabbit/publish
EOF
)

api_id() {
  aws apigatewayv2 get-apis --query "Items[?Name=='$NOMBRE_API'].ApiId | [0]" --output text
}

if [ "${1:-}" = "--borrar" ]; then
  ID=$(api_id)
  [ "$ID" = "None" ] && { ok "no existe $NOMBRE_API"; exit 0; }
  aws apigatewayv2 delete-api --api-id "$ID"
  guardar APIGW_URL ""
  ok "eliminado $NOMBRE_API ($ID)"
  exit 0
fi

# ---------- Datos de Entra ID (sin secretos: tenant y client id son publicos en el token) ----------
leer_env() { grep -E "^$1=" "$BACKEND/.env" | head -1 | cut -d= -f2- | tr -d "\"'\r"; }
TENANT=$(leer_env AZURE_TENANT_ID)
API_CLIENT=$(leer_env AZURE_API_CLIENT_ID)
[ -n "$TENANT" ] && [ -n "$API_CLIENT" ] || fallo "faltan AZURE_TENANT_ID / AZURE_API_CLIENT_ID en $BACKEND/.env"
[ -n "${FRONT_URL:-}" ] || fallo "no hay FRONT_URL en $ESTADO: ejecuta antes infra/deploy-frontend.sh"
[ -n "${API_URL:-}" ] || fallo "no hay API_URL en $ESTADO: ejecuta antes infra/servidor.sh"
ISSUER="https://login.microsoftonline.com/$TENANT/v2.0"

CORS=$(cat <<EOF
{"AllowOrigins":["$FRONT_URL"],
 "AllowMethods":["GET","POST","PUT","PATCH","DELETE","OPTIONS"],
 "AllowHeaders":["authorization","content-type","accept"],
 "ExposeHeaders":["content-disposition"],
 "AllowCredentials":false,
 "MaxAge":3600}
EOF
)
# Token v2 de Entra: aud = client id pelado; se acepta tambien la forma api://<id>.
JWT_CONF="{\"Issuer\":\"$ISSUER\",\"Audience\":[\"$API_CLIENT\",\"api://$API_CLIENT\"]}"

# ---------- API ----------
info "HTTP API $NOMBRE_API"
ID=$(api_id)
if [ "$ID" = "None" ]; then
  ID=$(aws apigatewayv2 create-api --name "$NOMBRE_API" --protocol-type HTTP \
    --description "TallerPro: front -> API Gateway (JWT Entra) -> EC2 (gateway Spring -> BFF)" \
    --cors-configuration "$CORS" --query ApiId --output text)
  ok "creado $ID"
else
  aws apigatewayv2 update-api --api-id "$ID" --cors-configuration "$CORS" >/dev/null
  ok "existente $ID (CORS actualizado)"
fi

# ---------- Authorizer JWT ----------
info "Authorizer JWT (issuer $ISSUER)"
AUTH=$(aws apigatewayv2 get-authorizers --api-id "$ID" --query "Items[?Name=='$NOMBRE_AUTH'].AuthorizerId | [0]" --output text)
if [ "$AUTH" = "None" ]; then
  AUTH=$(aws apigatewayv2 create-authorizer --api-id "$ID" --name "$NOMBRE_AUTH" --authorizer-type JWT \
    --identity-source '$request.header.Authorization' --jwt-configuration "$JWT_CONF" \
    --query AuthorizerId --output text)
  ok "creado $AUTH"
else
  aws apigatewayv2 update-authorizer --api-id "$ID" --authorizer-id "$AUTH" --jwt-configuration "$JWT_CONF" >/dev/null
  ok "existente $AUTH (actualizado)"
fi

# ---------- Integracion: proxy HTTP a la EC2 conservando la ruta original ----------
info "Integracion -> $API_URL"
INT=$(aws apigatewayv2 get-integrations --api-id "$ID" --query "Items[0].IntegrationId" --output text)
INT_ARGS=(--integration-method ANY --integration-uri "$API_URL" --payload-format-version 1.0
          --timeout-in-millis 29000 --request-parameters '{"overwrite:path":"$request.path"}')
if [ "$INT" = "None" ]; then
  INT=$(aws apigatewayv2 create-integration --api-id "$ID" --integration-type HTTP_PROXY "${INT_ARGS[@]}" \
    --query IntegrationId --output text)
  ok "creada $INT"
else
  aws apigatewayv2 update-integration --api-id "$ID" --integration-id "$INT" "${INT_ARGS[@]}" >/dev/null
  ok "existente $INT (actualizada)"
fi

# ---------- Rutas ----------
info "Rutas (una por endpoint, todas con JWT + scope $SCOPE)"
EXISTENTES=$(aws apigatewayv2 get-routes --api-id "$ID" \
  --query "Items[].[RouteKey,RouteId,AuthorizerId,Target]" --output text)
creadas=0; actualizadas=0; iguales=0; borradas=0
while IFS= read -r ruta; do
  [ -z "$ruta" ] && continue
  fila=$(awk -F'\t' -v k="$ruta" '$1==k' <<<"$EXISTENTES")
  if [ -z "$fila" ]; then
    aws apigatewayv2 create-route --api-id "$ID" --route-key "$ruta" --target "integrations/$INT" \
      --authorization-type JWT --authorizer-id "$AUTH" --authorization-scopes "$SCOPE" >/dev/null
    creadas=$((creadas + 1))
  else
    IFS=$'\t' read -r _ rid aid target <<<"$fila"
    if [ "$aid" != "$AUTH" ] || [ "$target" != "integrations/$INT" ]; then
      aws apigatewayv2 update-route --api-id "$ID" --route-id "$rid" --target "integrations/$INT" \
        --authorization-type JWT --authorizer-id "$AUTH" --authorization-scopes "$SCOPE" >/dev/null
      actualizadas=$((actualizadas + 1))
    else
      iguales=$((iguales + 1))
    fi
  fi
done <<<"$RUTAS"
# Rutas que ya no estan en la lista
while IFS=$'\t' read -r key rid _; do
  [ -z "$key" ] && continue
  grep -qxF "$key" <<<"$RUTAS" && continue
  aws apigatewayv2 delete-route --api-id "$ID" --route-id "$rid"
  echo "    borrada $key"
  borradas=$((borradas + 1))
done <<<"$EXISTENTES"
ok "$(grep -c . <<<"$RUTAS") rutas: $creadas creadas, $actualizadas actualizadas, $iguales sin cambios, $borradas borradas"

# ---------- Stage ----------
info "Stage \$default (auto-deploy, throttling 100/50)"
THROTTLE='{"ThrottlingBurstLimit":100,"ThrottlingRateLimit":50}'
if aws apigatewayv2 get-stage --api-id "$ID" --stage-name '$default' >/dev/null 2>&1; then
  aws apigatewayv2 update-stage --api-id "$ID" --stage-name '$default' --auto-deploy \
    --default-route-settings "$THROTTLE" >/dev/null
else
  aws apigatewayv2 create-stage --api-id "$ID" --stage-name '$default' --auto-deploy \
    --default-route-settings "$THROTTLE" >/dev/null
fi
URL=$(aws apigatewayv2 get-api --api-id "$ID" --query ApiEndpoint --output text)
guardar APIGW_URL "$URL"
ok "$URL"

# ---------- Prueba rapida ----------
info "Prueba (puede tardar unos segundos en propagarse)"
sleep 5
c=$(curl -s -o /dev/null -w '%{http_code}' "$URL/api/v1/ordenes")
echo "    sin token GET /api/v1/ordenes        -> $c (esperado 401)"
c=$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer x.y.z' "$URL/api/v1/ordenes")
echo "    token invalido                       -> $c (esperado 401)"
c=$(curl -s -o /dev/null -w '%{http_code}' "$URL/api/no-existe")
echo "    ruta no publicada                    -> $c (esperado 404)"
h=$(curl -s -o /dev/null -D - -X OPTIONS "$URL/api/v1/ordenes" -H "Origin: $FRONT_URL" \
      -H 'Access-Control-Request-Method: POST' -H 'Access-Control-Request-Headers: authorization,content-type' \
    | tr -d '\r' | grep -i '^access-control-allow-origin' || true)
echo "    preflight desde el front             -> ${h:-sin access-control-allow-origin}"
h=$(curl -s -o /dev/null -D - -X OPTIONS "$URL/api/v1/ordenes" -H 'Origin: https://evil.example' \
      -H 'Access-Control-Request-Method: POST' | tr -d '\r' | grep -i '^access-control-allow-origin' || true)
echo "    preflight desde otro origen          -> ${h:-sin access-control-allow-origin (correcto)}"
echo
ok "Siguiente: bash infra/deploy-frontend.sh (compila el front contra $URL)"
