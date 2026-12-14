# tallerpro-deploy

Infraestructura y despliegue de **TallerPro**: Docker Compose de producción y de desarrollo,
la configuración del cluster RabbitMQ y la guía de despliegue.

| Archivo | Qué es |
|---|---|
| `docker-compose.prod.yml` | Producción en un host: Kafka 3 nodos (KRaft), RabbitMQ 2 nodos, 4 PostgreSQL, microservicios, BFF, gateway y frontend |
| `docker-compose.infra.yml` | Desarrollo local: Kafka y RabbitMQ de 1 nodo + red `tallerpro-net` |
| `rabbitmq/rabbitmq.conf` | Formación del cluster RabbitMQ, colas quorum y manejo de particiones |
| `.env.example` | Plantilla de variables (copiar a `.env`, que **nunca** se versiona) |
| `DEPLOY.md` | Guía completa: requisitos del host, orden de arranque, verificación y operación |

## Estructura de carpetas esperada

El compose construye cada imagen desde rutas relativas, así que este repo se clona como la
carpeta `Backend/` y cada microservicio se clona **dentro** de ella (son repos propios y este
repo los ignora):

```
TallerPro/
├── Backend/                     <- este repo (tallerpro-deploy)
│   ├── docker-compose.prod.yml
│   ├── .env                     <- creado a partir de .env.example (no versionado)
│   ├── api-gateway/
│   ├── ms-tallerpro-bff/
│   ├── ms-tallerpro-jobs/
│   ├── ms-tallerpro-catalog/
│   ├── ms-tallerpro-notify/
│   ├── ms-tallerpro-report/
│   └── ms-tallerpro-audit/
└── Frontend/
```

```bash
mkdir TallerPro && cd TallerPro
git clone https://github.com/TallerPRO/tallerpro-deploy.git Backend
cd Backend
for r in api-gateway ms-tallerpro-bff ms-tallerpro-jobs ms-tallerpro-catalog \
         ms-tallerpro-notify ms-tallerpro-report ms-tallerpro-audit; do
  git clone https://github.com/TallerPRO/$r.git
done
git clone https://github.com/TallerPRO/Frontend.git ../Frontend
```

Mientras las ramas de producción no estén mergeadas en `main`, haz checkout en cada repo de
la rama que corresponda antes de construir.

## Levantar producción

```bash
cp .env.example .env        # completar; `grep CAMBIAR_ .env` y `grep "<" .env` no deben devolver nada
docker compose -f docker-compose.prod.yml --env-file .env config -q
docker compose -f docker-compose.prod.yml --env-file .env build
docker compose -f docker-compose.prod.yml --env-file .env up -d --wait
```

El flujo de llamadas es **frontend → api-gateway → ms-tallerpro-bff → microservicio**.
Solo se publican los puertos del frontend y del gateway. Los detalles están en `DEPLOY.md`.
