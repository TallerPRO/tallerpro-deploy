# Despliegue de TallerPro en producción

Guía para levantar TallerPro completo en un host con Docker Compose usando
`Backend/docker-compose.prod.yml` y `Backend/.env`.

> El entorno de **desarrollo** no cambia: `docker-compose.infra.yml` (Kafka y RabbitMQ de
> 1 nodo) y el `docker-compose.yml` de cada microservicio siguen igual.

---

## 1. Arquitectura del compose de producción

| Capa | Servicios | Expuesto al host |
|---|---|---|
| Borde | `frontend` (nginx + Astro estático, proxea `/api/` al gateway), `api-gateway` | **Sí**: `FRONTEND_HTTP_PORT` (80) y `GATEWAY_HTTP_PORT` (8080, por defecto solo en 127.0.0.1) |
| BFF | `ms-tallerpro-bff` (8084): único destino del gateway, reparte `/api/**` a los microservicios y arma vistas agregadas (`/api/bff/**`) | No |
| Microservicios | `ms-tallerpro-jobs` (8081), `-catalog` (8082), `-notify` (8083), `-report` (8085), `-audit` (8086) | No |
| Kafka (HA) | `kafka-1`, `kafka-2`, `kafka-3` (KRaft, broker + controller) + `kafka-init` | No |
| RabbitMQ (HA) | `rabbitmq-1`, `rabbitmq-2` (cluster, colas quorum) | No |
| Datos | `db-jobs`, `db-catalog`, `db-report`, `db-audit` (PostgreSQL 16) | No |
| Herramientas (opcional) | `kafka-ui` (solo con `--profile tools`, en 127.0.0.1, con login y de solo lectura) | Solo en 127.0.0.1 |

Redes:

- `apps`: frontend, gateway, BFF y microservicios. Tiene salida a Internet para descargar el JWKS
  de Azure AD y para el SMTP.
- `datos`: red **interna**, sin salida a Internet ni puertos publicables. Ahí están las
  BDs, Kafka y RabbitMQ.

Todos los microservicios arrancan con `SPRING_PROFILES_ACTIVE=prod`, que carga su
`application-prod.yml`:

- JWT de Azure AD **siempre** activo (`jwt-enabled: true` fijo) y `dev-roles` vacío. El
  usuario ficticio de desarrollo no existe en producción.
- Swagger/OpenAPI apagado (`springdoc.api-docs.enabled=false`, `swagger-ui.enabled=false`).
- Actuator expone solo `health`, con `show-details: never`. No hay `/env`, `/heapdump`,
  `/metrics` ni `/gateway`.
- Contraseñas sin valor por defecto. Si falta `DB_PASSWORD`, `RABBITMQ_PASSWORD`,
  `AZURE_TENANT_ID`, etc., el servicio no arranca.

### Por qué KRaft y no ZooKeeper (rúbrica EP6: "3 ZooKeeper + 3 brokers")

ZooKeeper quedó **deprecado en Kafka 3.x y se eliminó en Kafka 4.0**. Su reemplazo oficial
es **KRaft**, un quorum Raft de *controllers* integrado en Kafka. Esta es la
correspondencia con la rúbrica:

| Rúbrica | Implementación |
|---|---|
| 3 ZooKeeper (quorum de metadatos) | 3 *controllers* KRaft (`KAFKA_CONTROLLER_QUORUM_VOTERS=1@kafka-1:9093,2@kafka-2:9093,3@kafka-3:9093`). Toleran la caída de 1. |
| 3 brokers | Los mismos 3 nodos actúan como broker (`KAFKA_PROCESS_ROLES=broker,controller`) |

El resultado es la misma tolerancia a fallos (quorum de 3 y RF 3) con menos piezas que operar.

Parámetros de alta disponibilidad de Kafka:

- `KAFKA_DEFAULT_REPLICATION_FACTOR=3`
- `KAFKA_MIN_INSYNC_REPLICAS=2`
- `KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=3`
- `KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR=3`
- `KAFKA_TRANSACTION_STATE_LOG_MIN_ISR=2`

`kafka-init` crea los 5 topics con 3 particiones, RF 3 y `min.insync.replicas=2`. Como
jobs produce con `acks=all`, una escritura queda confirmada en al menos 2 brokers, así que
se tolera la caída de 1 broker sin perder mensajes.

| Topic | Política |
|---|---|
| `jobs.events` | delete, retención 7 días |
| `audit.timeline` | compact, `min.compaction.lag.ms` 7 días |
| `jobs.events.report.DLT`, `jobs.events.audit.DLT`, `audit.timeline.DLT` | delete, retención 30 días |

### RabbitMQ en cluster de 2 nodos

- Hostnames fijos `rabbitmq-1` y `rabbitmq-2`, con nodos Erlang `rabbit@rabbitmq-1` y
  `rabbit@rabbitmq-2`.
- Ambos comparten `RABBITMQ_ERLANG_COOKIE` (definida en `.env`).
- El cluster se forma por configuración, en `rabbitmq/rabbitmq.conf`
  (`cluster_formation.classic_config.nodes.*`). El nodo que arranca primero forma el
  cluster y el otro se une solo.
- `default_queue_type = quorum`: las colas `q.cmd.*` y `q.cmd.*.dlq` que declaran jobs y
  notify se crean como **colas quorum**, replicadas en ambos nodos. No hizo falta tocar
  `RabbitMQConfig`, porque todas las colas son `durable`, sin prioridad y sin `exclusive`.
- jobs y notify se conectan con `spring.rabbitmq.addresses=${RABBITMQ_ADDRESSES}`
  (`rabbitmq-1:5672,rabbitmq-2:5672`) y reconectan al otro nodo si uno cae.

> **Limitación de 2 nodos (verificada):** una cola quorum necesita mayoría para aceptar
> escrituras. Con 2 réplicas la mayoría es 2/2. Si cae un nodo, **no se pierden mensajes**
> (están replicados), pero las colas no aceptan publicaciones hasta que el nodo vuelve.
> Para que el sistema siga disponible con un nodo caído hace falta un **3.er nodo**: agregar
> `rabbitmq-3` y `cluster_formation.classic_config.nodes.3`. Mientras tanto, el Outbox de
> jobs reintenta y RabbitMQ conserva los comandos pendientes.

---

## 2. Requisitos

- Docker Engine 24+ con Docker Compose v2.20+ (usa `depends_on.condition`,
  `service_completed_successfully` y `--wait`).
- **RAM:**

  | | RAM |
  |---|---|
  | Mínimo | **8 GB** |
  | Recomendado | **16 GB** |

  Medido en reposo con todo levantado: ≈ 4,3 GB.

  | Componente | Uso típico | Límite en compose |
  |---|---|---|
  | 3 × Kafka (heap 512 MB) | ~0,45 GB c/u | 1 GB c/u (3 GB) |
  | 2 × RabbitMQ | ~0,13 GB c/u | 768 MB c/u (1,5 GB) |
  | 4 × PostgreSQL | ~0,05–0,08 GB c/u | 384 MB c/u (1,5 GB) |
  | 7 × Spring Boot (gateway + BFF + 5 ms) | ~0,22–0,38 GB c/u | 640 MB c/u (4,4 GB) |
  | frontend (nginx) | ~15 MB | 128 MB |
  | kafka-ui (opcional) | ~0,26 GB | 512 MB |
  | **Suma de límites** | | **≈ 10,6 GB** (≈ 11,1 GB con kafka-ui) |

- Disco: SSD con ≥ 20 GB libres para volúmenes (Kafka, RabbitMQ, PostgreSQL) más imágenes.
- Salida a Internet desde el host hacia `login.microsoftonline.com` (JWKS de Azure AD) y
  hacia el servidor SMTP.
- Un **reverse proxy con TLS** delante del frontend (Caddy, nginx, Traefik o un balanceador
  de nube). El compose sirve HTTP plano.

---

## 3. Preparar `.env`

`Backend/.env` es el archivo que lee `docker-compose.prod.yml`. **Nunca se versiona** (está
en `.gitignore`) y **nunca entra en una imagen** (está en `.dockerignore`).

1. Si no existe, copia la plantilla: `cp .env.example .env`.
2. Genera contraseñas aleatorias. No uses `$` en los valores, porque compose lo interpreta
   como variable.

   ```bash
   openssl rand -base64 32 | tr -d '/+='            # contraseñas
   openssl rand -hex 32                             # RABBITMQ_ERLANG_COOKIE
   docker run --rm apache/kafka:3.9.1 /opt/kafka/bin/kafka-storage.sh random-uuid   # KAFKA_CLUSTER_ID
   ```

   En PowerShell:

   ```powershell
   $b = New-Object byte[] 32
   [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
   [Convert]::ToBase64String($b)
   ```

3. Completa todo lo que diga `CAMBIAR_...`. Esta información solo la tiene el equipo:

   | Variable | Qué es |
   |---|---|
   | `AZURE_TENANT_ID` | Directory (tenant) ID del tenant corporativo |
   | `AZURE_API_CLIENT_ID` | Client ID del App Registration de la **API** (audience `api://<id>`) |
   | `PUBLIC_AZURE_CLIENT_ID` | Client ID del App Registration de la **SPA** |
   | `PUBLIC_API_SCOPE` | `api://<AZURE_API_CLIENT_ID>/TallerPro.Access` |
   | `FRONTEND_ORIGINS` | Origen(es) exacto(s) del frontend, p. ej. `https://tallerpro.midominio.cl` |
   | `PUBLIC_BFF_BASE_URL` | El mismo origen que el frontend (nginx proxea `/api/`) |
   | `PUBLIC_AZURE_REDIRECT_URI`, `PUBLIC_AZURE_POST_LOGOUT_URI` | `https://<dominio>/auth/callback` y `https://<dominio>/login`. Deben estar registradas en la SPA de Azure. |
   | `PUBLIC_WORKSHOPS` | JSON con los talleres (UUID y nombre), entre comillas simples |
   | `SMTP_HOST`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_FROM` | Cuenta de correo saliente. Pon `SMTP_ENABLED=true` cuando estén listas. |

4. Valores fijos del HA, que no conviene cambiar:

   ```
   KAFKA_BOOTSTRAP_SERVERS=kafka-1:9092,kafka-2:9092,kafka-3:9092
   KAFKA_REPLICAS=3
   RABBITMQ_ADDRESSES=rabbitmq-1:5672,rabbitmq-2:5672
   ```

5. Comprobación: este comando **no debe imprimir nada**.

   ```bash
   grep -n 'CAMBIAR_\|<' .env | grep -v '^[0-9]*:#'
   ```

   Las variables `PUBLIC_*` se incrustan en el JS del navegador: son públicas por diseño.
   **Nunca** pongas un secreto en una variable `PUBLIC_*`.

---

## 4. Build y arranque

Todos los comandos se ejecutan desde `Backend/`:

```bash
cd Backend
# 1) Validar: sale con error si falta una variable obligatoria (":?")
docker compose -f docker-compose.prod.yml --env-file .env config -q

# 2) Construir imágenes (multi-stage; Java 25 para gateway/bff/jobs/catalog/notify, 17 para report/audit)
docker compose -f docker-compose.prod.yml --env-file .env build

# 3) Levantar y esperar a que todo esté healthy
docker compose -f docker-compose.prod.yml --env-file .env up -d --wait
```

Si cambian las `PUBLIC_*` hay que reconstruir el frontend:
`docker compose ... build frontend && docker compose ... up -d frontend`.

### Orden de arranque (lo resuelve `depends_on` con `condition`)

1. `kafka-1`, `kafka-2`, `kafka-3`, `rabbitmq-1`, `rabbitmq-2` y los 4 `db-*`, en paralelo,
   hasta quedar *healthy*.
2. `kafka-init`: espera a los 3 brokers, crea o corrige los topics y termina con código 0.
3. `ms-tallerpro-catalog` (requiere `db-catalog`) y `ms-tallerpro-notify` (requiere ambos
   RabbitMQ).
4. `ms-tallerpro-jobs` (requiere `db-jobs`, `kafka-init` OK, ambos RabbitMQ y catalog
   healthy), y `ms-tallerpro-report` y `ms-tallerpro-audit` (requieren su BD y
   `kafka-init` OK).
5. `ms-tallerpro-bff`, cuando jobs, catalog, report y audit están healthy.
6. `api-gateway`, cuando el BFF está healthy.
7. `frontend`, cuando el gateway está healthy.

### Kafka UI (opcional, para la demo)

```bash
docker compose -f docker-compose.prod.yml --env-file .env --profile tools up -d kafka-ui
# Desde tu PC, por túnel SSH:  ssh -L 8090:127.0.0.1:8090 usuario@servidor
# http://localhost:8090  (usuario/clave: KAFKA_UI_USER / KAFKA_UI_PASSWORD)
# Al terminar:
docker compose -f docker-compose.prod.yml --env-file .env --profile tools stop kafka-ui
```

Kafka UI está en modo solo lectura y muestra los 5 topics con 3 particiones × RF 3.

---

## 5. Verificación

```bash
C="docker compose -f docker-compose.prod.yml --env-file .env"

# Estado: todo "healthy"; kafka-init "exited (0)"
$C ps -a
$C logs kafka-init          # lista los 5 topics con ReplicationFactor: 3 y min.insync.replicas=2
```

**Kafka: RF 3 e ISR de 3**

```bash
$C exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:9092 --describe --topic jobs.events
#  Topic: jobs.events  PartitionCount: 3  ReplicationFactor: 3  Configs: min.insync.replicas=2,...
#   Partition: 0  Leader: 2  Replicas: 2,3,1  Isr: 2,3,1
#   Partition: 1  Leader: 3  Replicas: 3,1,2  Isr: 3,1,2
#   Partition: 2  Leader: 1  Replicas: 1,2,3  Isr: 1,2,3

# Quorum KRaft (3 votantes)
$C exec kafka-1 /opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server kafka-1:9092 describe --status

# No debe listar nada si todo está sano
$C exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:9092 --describe --under-replicated-partitions
```

> En Git Bash para Windows, antepón `MSYS_NO_PATHCONV=1` a estos comandos para que no
> convierta `/opt/...` en una ruta de Windows.

**RabbitMQ: cluster de 2 nodos y colas quorum**

```bash
$C exec rabbitmq-1 rabbitmqctl cluster_status        # Running Nodes: rabbit@rabbitmq-1, rabbit@rabbitmq-2
$C exec rabbitmq-1 rabbitmqctl list_queues name type members
# q.cmd.email  quorum  [rabbit@rabbitmq-1, rabbit@rabbitmq-2]  (igual para bay/quote y sus .dlq)
```

**Prueba de tolerancia a fallos** (opcional, hacerla antes de abrir el servicio al público):

```bash
$C stop kafka-2      # jobs sigue publicando (acks=all con ISR=2); --under-replicated-partitions lista las particiones
$C start kafka-2     # el ISR vuelve a 3 solo
```

**Smoke test por el gateway y el frontend** (sustituye `<dominio>`):

```bash
curl -s  https://<dominio>/api/v1/ordenes -o /dev/null -w '%{http_code}\n'        # 401 sin token
curl -s  http://127.0.0.1:8080/actuator/health                                    # {"groups":[...],"status":"UP"}
curl -s  http://127.0.0.1:8080/actuator/env -o /dev/null -w '%{http_code}\n'      # 401
curl -s  https://<dominio>/.env -o /dev/null -w '%{http_code}\n'                   # 404
# Con token real (MSAL o az cli, con el scope de la API):
curl -s -H "Authorization: Bearer $TOKEN" https://<dominio>/api/v1/servicios      # 200
```

El token va **siempre** en el header `Authorization`, nunca en la URL.

Resultado esperado de la auditoría de endpoints (verificado en local con este compose):

| Ruta (vía gateway o frontend) | Sin token |
|---|---|
| `/actuator/health` | 200 (sin detalles) |
| `/actuator/env`, `/actuator/heapdump`, `/actuator/gateway/routes` | 401 |
| `/api/v1/ordenes`, `/api/v1/admin/kafka/**`, `/api/report/**`, `/api/audit/**` | 401 (`/admin/kafka` además exige rol Admin → 403) |
| `/v3/api-docs`, `/swagger-ui.html` | 401 en el gateway; deshabilitados en los servicios |
| `/.env`, `/.git/config` en el frontend | 404 |
| notify (`/api/v1/notificaciones`) | No se rutea en el gateway; solo es accesible dentro de la red y exige JWT con rol Admin |

---

## 6. Operación

- **Logs:** `$C logs -f ms-tallerpro-jobs`. Rotan solos (json-file, 5 × 10 MB por contenedor).
- **Actualizar una versión:** ajusta `IMAGE_TAG`, luego `$C build` y `$C up -d --wait`. Los
  volúmenes se conservan.
- **Backups:** haz un `pg_dump` diario de cada `db-*`:

  ```bash
  $C exec db-jobs pg_dump -U "$JOBS_DB_USER" tallerpro_jobs > jobs.sql
  ```

  Respalda también los volúmenes `tallerpro-prod_*`.
- **Nunca uses `down -v` en producción:** borra BDs, Kafka y RabbitMQ.

### Rotación de secretos

| Secreto | Procedimiento |
|---|---|
| `*_DB_PASSWORD` | La contraseña quedó grabada en el volumen al crear la BD. Cambiarla en `.env` **no basta**. 1) `$C exec db-jobs psql -U "$JOBS_DB_USER" -d tallerpro_jobs -c "ALTER USER <usuario> PASSWORD '<nueva>';"` 2) actualiza `.env` 3) `$C up -d ms-tallerpro-jobs` (recrea el servicio). Repite para cada BD. |
| `RABBITMQ_PASSWORD` | 1) `$C exec rabbitmq-1 rabbitmqctl change_password <RABBITMQ_USER> '<nueva>'` (se replica al cluster) 2) actualiza `.env` 3) `$C up -d ms-tallerpro-jobs ms-tallerpro-notify` |
| `RABBITMQ_ERLANG_COOKIE` | Actualiza `.env` y luego `$C up -d --force-recreate rabbitmq-1 rabbitmq-2` (ambos a la vez). Los datos se conservan. |
| `KAFKA_UI_PASSWORD` | Actualiza `.env` y luego `$C --profile tools up -d kafka-ui` |
| `SMTP_PASSWORD` | Actualiza `.env` y luego `$C up -d ms-tallerpro-notify` |
| Secreto/certificados de Azure AD | No hay client secret en el backend: solo valida tokens con el JWKS público del tenant. Si cambia el App Registration, actualiza `AZURE_*` / `PUBLIC_*`, reconstruye el frontend y recrea los servicios. |
| `KAFKA_CLUSTER_ID` | **No rotar**: identifica el almacenamiento de los 3 brokers. |

Si `.env` se filtra, rota **todo** lo anterior y revisa los accesos.

---

## 7. Checklist pre-producción

- [ ] `grep CAMBIAR_ .env` no devuelve nada; `docker compose ... config -q` termina sin error.
- [ ] `.env` con permisos `600`, fuera de cualquier repo y sin copias en tickets o chats.
- [ ] Contraseñas aleatorias distintas por BD; RabbitMQ sin `guest`.
- [ ] `TALLERPRO_DEV_ROLES` **no** está definida; todos los servicios usan el perfil `prod`
      (los logs muestran `The following 1 profile is active: "prod"`).
- [ ] App Registrations de Azure: redirect URIs con `https://<dominio>`, app roles (`Admin`,
      `JefeTaller`, `Auditor`, `Cliente`, ...) asignados, `accessTokenAcceptedVersion = 2`.
- [ ] `FRONTEND_ORIGINS` contiene solo orígenes `https://` exactos.
- [ ] Reverse proxy con TLS (certificado válido, redirección 80→443, HSTS) delante del frontend.
- [ ] Firewall: solo 443 (y 80 para la redirección) abiertos. `GATEWAY_BIND_ADDRESS=127.0.0.1`
      salvo que el frontend se sirva desde otro origen.
- [ ] Kafka UI detenido (o solo por túnel SSH).
- [ ] `kafka-topics.sh --describe` con RF 3 / ISR 3; `rabbitmqctl cluster_status` con 2 nodos.
- [ ] Smoke test: 401 sin token, 200 con token, `/actuator/env` → 401, `/.env` → 404.
- [ ] Backups de PostgreSQL programados y **restauración probada**.
- [ ] Monitoreo y alertas sobre `docker compose ps` (unhealthy), espacio en disco y memoria.

---

## 8. Riesgos conocidos y pendientes

1. **`ddl-auto: update` en jobs y catalog:** no tienen migraciones, por eso Hibernate crea
   o altera el esquema. No borra columnas, pero tampoco versiona ni migra datos, y un cambio
   de entidad puede dejar el esquema a medias. **Pendiente:** Flyway (V1 = esquema actual)
   y luego `ddl-auto: validate`. report y audit ya usan Flyway con `validate`.
2. **Un solo host:** los 3 brokers y los 2 nodos de RabbitMQ comparten máquina y disco.
   Toleran la caída de un proceso, pero **no la del host**. Para HA real hay que repartirlos
   en hosts o zonas distintas (o usar servicios gestionados como MSK o Amazon MQ).
3. **RabbitMQ de 2 nodos:** las colas quorum no aceptan escrituras con un nodo caído (ver §1).
   Se recomienda un 3.er nodo.
4. **Sin TLS interno:** Kafka, RabbitMQ y PostgreSQL usan texto plano dentro de la red
   `datos` (interna y aislada). Kafka no tiene SASL/ACLs, así que cualquier contenedor de la
   red `datos` puede producir o consumir.
5. **Sin TLS en el borde:** el compose sirve HTTP; el TLS debe ponerlo un reverse proxy.
6. **Rutas inexistentes devuelven 500 en jobs y catalog:** p. ej. `/v3/api-docs` con
   Swagger apagado responde `500 "No static resource ..."` en vez de 404. El
   `GlobalExceptionHandler` captura `NoResourceFoundException` como error genérico. No
   expone datos sensibles y solo es alcanzable dentro de la red (el gateway responde 401
   antes). Conviene mapearlo a 404.
7. **`PUBLIC_*` horneadas en el build:** cambiar dominio, tenant o talleres obliga a
   reconstruir la imagen del frontend.
8. **Lint del frontend:** el `package-lock.json` tiene un conflicto de peers
   (`eslint-plugin-react@7` contra `eslint@10`). La imagen usa `npm ci --legacy-peer-deps`.
   Hay que actualizar el plugin y quitar el flag.
9. **Kafka 3.9.1:** última línea 3.x, con KRaft listo para producción. Migrar a 4.x más
   adelante no requiere ZooKeeper porque ya se usa KRaft.
10. **Healthchecks de las imágenes Java 25:** usan `bash` + `/dev/tcp`, porque
    `eclipse-temurin:25-jre` no trae curl ni wget. Si se cambia la imagen base, revisa el
    healthcheck.

## 10. Despliegue actual: backend en AWS (EC2) + frontend en Azure (Storage)

Montado desde cero el 2026-12-14 con los scripts de `infra/` (la cuenta AWS anterior ya no existe).
Todo es **idempotente**: volver a ejecutar un script reutiliza lo que ya existe.

| Pieza | Valor |
|---|---|
| Backend | EC2 `tallerpro-backend` (t3.large, Amazon Linux 2023, 40 GB gp3, 4 GB swap) en el Learner Lab, us-east-1. IP elástica (ver `infra/.local/estado.env`). |
| AWS API Gateway | HTTP API `tallerpro-api` (`https://<id>.execute-api.us-east-1.amazonaws.com`, en `estado.env` como `APIGW_URL`): entrada del front. Authorizer JWT de Entra (firma, vigencia, issuer, audience y scope `TallerPro.Access`), una ruta por endpoint, CORS solo para el front y throttling 100/50. Proxy HTTP a la API pública de la EC2 conservando la ruta. |
| API pública | `https://<ip-con-guiones>.sslip.io/api/**` → nginx del host (TLS Let's Encrypt, renovación por cron) → api-gateway `127.0.0.1:8080`. Fuera de `/api/` y `/actuator/health`, todo 404. |
| Frontend | Sitio web estático de la Storage Account `tallerprofrontcfb2d2` (grupo `rg-tallerpro-front`, eastus, suscripción *Azure for Students*): `https://tallerprofrontcfb2d2.z13.web.core.windows.net`. Error 404 → `app/index.html` (rutas SPA). |
| Security group | `tallerpro-sg`: 80/443 públicos; 22 **solo desde la IP del administrador** (`infra/ssh.sh abrir`). RabbitMQ, Kafka y las BDs no publican puertos. |
| CORS | `FRONTEND_ORIGINS` = URL del front; lo fija `deploy-backend.sh` al subir el `.env`. |

¿Por qué Storage y no Static Web Apps? *Azure for Students* tiene políticas de regiones que
bloquean Static Web Apps en todas sus regiones. ¿Por qué no S3? El Learner Lab no permite
CloudFront y sin HTTPS no funciona MSAL (Azure AD exige redirect URIs HTTPS y `crypto.subtle`
necesita contexto seguro).

### Scripts (`infra/`, ejecutar con Git Bash desde `Backend/`)

| Script | Qué hace |
|---|---|
| `bash infra/aws-provision.sh` | Crea/completa llave SSH, security group, EC2 (cloud-init: `infra/user-data.sh`) e IP elástica. |
| `bash infra/servidor.sh` | Certificado TLS (sslip.io, con nip.io de respaldo) y config de nginx. |
| `bash infra/deploy-backend.sh [servicio...]` | Clona/actualiza los repos de `infra/repos.conf` en la EC2 (exactamente `origin/<rama>`), sube el `.env`, build y `up --wait`. Sin argumentos: todo menos `frontend`. |
| `bash infra/deploy-backend.sh --env` | Solo sube el `.env` y recrea lo que cambió. |
| `bash infra/aws-apigateway.sh` | Crea/actualiza AWS API Gateway (authorizer JWT, 67 rutas, CORS, stage) y prueba 401/404/CORS. `--borrar` lo elimina. |
| `bash infra/deploy-frontend.sh` | Build de Astro con las URLs de prod y publicación en Azure (borra lo que ya no existe). Usa `APIGW_URL` como API si existe. |
| `bash infra/estado.sh` | Inicia la EC2 si el Learner Lab la apagó, abre SSH a tu IP y muestra contenedores y URLs. |
| `bash infra/ssh.sh` | SSH (`ssh.sh '<cmd>'` para un comando; `ssh.sh abrir` para tu IP nueva). |
| `bash infra/ssh.sh tunel rabbit` | Consola RabbitMQ (DLQ `q.cmd.*.dlq`) en `http://localhost:15672`. |
| `bash infra/ssh.sh tunel kafka-ui` | Kafka UI en `http://localhost:8090`. |

Local y fuera de git (`infra/.local/`): llave `tallerpro-key.pem`, `estado.env` (IDs/URLs) y
`known_hosts`. **Si se pierde la llave** no hay acceso SSH: guárdala en un lugar seguro.

### Validación del JWT en dos capas

| Capa | Valida | Responde |
|---|---|---|
| AWS API Gateway | Firma (JWKS de Entra), `exp`, `iss` = tenant, `aud` = App 2 · API, scope `TallerPro.Access` | 401 sin token o token inválido; 403 sin el scope; 404 ruta no publicada |
| BFF (Spring Security) | Lo mismo otra vez (confianza cero) + rol por prefijo de ruta | 401 / 403 por rol |
| Microservicio | JWT + `@PreAuthorize` fino por endpoint | 403 por rol |

**Nuevo endpoint en el backend:** agrégalo a `RUTAS` en `infra/aws-apigateway.sh` y vuelve a
ejecutarlo; si no, AWS responde 404 aunque el microservicio lo tenga.

### Flujo de un cambio

- **Código de un microservicio:** commit + push en su repo → `bash infra/deploy-backend.sh ms-tallerpro-xxx`.
  El script avisa si tienes cambios sin commit/push o si estás en otra rama que la de `repos.conf`.
- **Otra rama en prod:** edita `infra/repos.conf` → `deploy-backend.sh <servicio>`.
- **Compose / rabbitmq.conf:** push en `tallerpro-deploy` → `deploy-backend.sh` (todo).
- **Secretos / configuración:** edita `Backend/.env` local → `deploy-backend.sh --env`.
- **Frontend:** `bash infra/deploy-frontend.sh` (publica tu copia local).
- **Credenciales vencidas:** AWS → copia las de *AWS Details* del Learner Lab a `~/.aws/credentials` `[default]`; Azure → `az login`.

### Azure AD (MSAL): modelo de 2 App Registrations (tenant `tallerprosemestral`)

| | App 1 · Portal | App 2 · API |
|---|---|---|
| Registro | `AplicacionTallerPROsemestral` (`3b120135-1566-46f2-ad6e-27e8236ff15a`) | `TallerPro` (`11da345b-f73c-4ac6-8102-bab455d52322`) |
| Rol | SPA: inicia sesión y pide el token de la API | Recurso protegido: lo validan gateway, BFF y microservicios |
| Configuración | Plataforma **SPA** con redirect URIs; permiso delegado `TallerPro.Access` (consentimiento de administrador concedido); sin scopes, roles ni secretos | `api://11da345b-…`, scope `TallerPro.Access`, **app roles** (Admin, JefeTaller, Mecanico, Auditor, Cliente), tokens v2; sin redirect URIs |
| Dónde se usa | `PUBLIC_AZURE_CLIENT_ID` (front) e `infra/seed-datos.py` | `PUBLIC_API_SCOPE` (front) y `AZURE_API_CLIENT_ID` (backend: valida `aud`) |

Los roles se asignan en **Aplicaciones empresariales → TallerPro (API) → Usuarios y grupos** y llegan en el
claim `roles` del **access token** (el front los lee de ahí, no del ID token).

Redirect URIs SPA del Portal (exactas):

- `https://tallerprofrontcfb2d2.z13.web.core.windows.net/auth/callback/` y `.../login/`
- `http://localhost:4321/auth/callback` y `http://localhost:4321/login` (desarrollo)

Azure CLI no sirve para pedir tokens de la API con cuentas de Duoc (política del tenant, error
530035): `infra/seed-datos.py` inicia sesión con el Portal en el navegador (PKCE), igual que el front.
