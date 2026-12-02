# health-authorizations-gitops

Estado deseado en Kubernetes de la [API de autorizaciones de servicios de salud](https://github.com/AlexRojas14/health-authorizations-api). **Argo CD** aplica este repositorio y corrige cualquier diferencia con el clúster. Los cambios a los ambientes se hacen con commits, así que el historial de Git es también el historial de despliegues, y un *rollback* es un `git revert`.

El código de la aplicación y este repositorio están separados a propósito:

- El pipeline de la API no necesita credenciales del clúster; solo puede hacer commits aquí.
- Los permisos de cada repositorio son distintos: cualquiera puede contribuir a la API, pero producción solo cambia con un pull request revisado aquí.
- Un cambio de configuración (réplicas, límites) no dispara un build de la aplicación.

## Estructura

```
apps/health-authorizations/
  base/                    manifiestos comunes a todos los ambientes
    api.yaml               Deployment + Service de la API
    api-scaling.yaml       HorizontalPodAutoscaler + PodDisruptionBudget
    migrations-job.yaml    Job de migraciones (hook de Argo CD)
    consumer.yaml          consumidor de eventos de ejemplo
    network-policies.yaml  denegación por defecto + tráfico permitido
    serviceaccount.yaml    identidad de los pods, sin token de la API de Kubernetes
  overlays/
    dev/                   1 réplica, dependencias en el clúster, usuarios de demo
    prod/                  3–10 réplicas, servicios administrados, TLS, External Secrets
infrastructure/dev/        SQL Server, RabbitMQ y Aspire Dashboard (solo dev)
argocd/
  root.yaml                app of apps: lo único que se aplica a mano
  project.yaml             AppProject: qué repositorio, namespaces y tipos se permiten
  apps/                    una Application por ambiente
scripts/
  validate.ps1             valida todo sin clúster
  create-dev-secrets.ps1   crea los secretos de dev (nunca en Git)
```

## Ambientes

| | dev | prod |
|---|---|---|
| Namespace | `health-authorizations-dev` | `health-authorizations-prod` |
| Sincronización | automática, con `prune` y `selfHeal` | manual (rol `deployer`) |
| Cambio de versión | commit del pipeline en cada push a `main` de la API | pull request revisado |
| Réplicas de la API | 1–2 | 3–10 |
| SQL Server, RabbitMQ | en el clúster (`infrastructure/dev`) | servicios administrados |
| Telemetría | Aspire Dashboard | OpenTelemetry Collector |
| Secretos | `scripts/create-dev-secrets.ps1` | Azure Key Vault → External Secrets |
| Entrada | `http://health-authorizations.localtest.me` | HTTPS con cert-manager |

**Promoción a prod**: un pull request que copia a `overlays/prod/kustomization.yaml` las etiquetas que ya corren en dev. Después de aprobarlo y hacer merge, alguien con el rol `deployer` presiona *Sync* en Argo CD. Las etiquetas son el commit de la API, así que se sabe exactamente qué código corre en cada ambiente.

## Orden del despliegue

Argo CD aplica los recursos por *sync waves* y espera que cada ola esté sana antes de seguir:

| Ola | Recursos |
|---|---|
| -3 | Namespace (con Pod Security `restricted`) |
| -2 | ServiceAccount, NetworkPolicies, ExternalSecrets (prod) |
| -1 | Job de migraciones, como *hook* `Sync` |
| 0 | ConfigMaps, API, Service, HPA, PDB, consumidor, Ingress |

Si las migraciones fallan, la sincronización se detiene y la versión anterior de la API sigue atendiendo. Las migraciones de EF Core deben ser compatibles hacia atrás (*expand/contract*), porque durante el *rolling update* conviven pods de la versión anterior y de la nueva.

## Decisiones de seguridad

- **Pod Security Standards `restricted`** en los namespaces de la aplicación: el clúster rechaza pods que corran como root, escalen privilegios o conserven *capabilities*.
- **Contenedores**: usuario sin privilegios (uid 1654), sistema de archivos de solo lectura (con `/tmp` en memoria), `drop: [ALL]` y perfil seccomp `RuntimeDefault`.
- **Sin token de Kubernetes** en los pods (`automountServiceAccountToken: false`): la aplicación no usa la API del clúster.
- **NetworkPolicies**: todo denegado por defecto. La API solo recibe tráfico del ingress controller y solo sale a SQL Server, RabbitMQ y el colector de telemetría.
- **Mínimo privilegio en SQL Server**: la API usa `health_app` (lee y escribe datos, sin DDL). Las migraciones usan `health_migrations` (dueño del esquema) en un job aparte. Si la API se ve comprometida, no puede alterar ni borrar tablas.
- **Secretos fuera de Git**: en prod los guarda Azure Key Vault; External Secrets los copia al clúster y los refresca cada hora, así que rotar una contraseña no requiere un commit. El `ClusterSecretStore` `azure-key-vault` lo provee el equipo de plataforma y se autentica en Key Vault con Workload Identity, sin claves guardadas.
- **AppProject**: limita las aplicaciones a este repositorio, a sus tres namespaces y a un único tipo de recurso de clúster (`Namespace`).

## Validación sin clúster

```powershell
./scripts/validate.ps1
```

Solo requiere `kubectl` y Docker. Hace tres cosas:

1. Renderiza cada overlay con `kubectl kustomize`.
2. Valida el resultado con **kubeconform** contra los esquemas de Kubernetes y los CRDs de Argo CD y External Secrets.
3. Busca configuraciones inseguras con **Trivy** (falla en HIGH/CRITICAL).

Las excepciones aceptadas están en [`.trivyignore.yaml`](.trivyignore.yaml), cada una con su justificación y limitada al archivo donde aplica.

## Levantar dev en un clúster local

Requisitos:

- Un clúster local, por ejemplo Kubernetes de Docker Desktop o `kind`, con al menos 6 GB de memoria para Docker (SQL Server usa 2 GB).
- [ingress-nginx](https://kubernetes.github.io/ingress-nginx/deploy/).
- Argo CD:

```powershell
kubectl create namespace argocd
kubectl apply -n argocd --server-side -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
```

Pasos:

1. Crear los secretos. Los lee del `.env` del repositorio de la API y genera las contraseñas de los logins SQL en `.env.dev`, que no se versiona:

   ```powershell
   ./scripts/create-dev-secrets.ps1
   ```

2. Aplicar la aplicación raíz; Argo CD crea el resto:

   ```powershell
   kubectl apply -f argocd/root.yaml
   ```

3. Seguir el progreso en la interfaz de Argo CD:

   ```powershell
   kubectl port-forward -n argocd svc/argocd-server 8443:443
   ```

   Se abre en `https://localhost:8443`. El usuario es `admin`; la contraseña se obtiene con:

   ```powershell
   kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}"
   ```

   El valor está en base64.

4. Probar la API en `http://health-authorizations.localtest.me/scalar`. Los usuarios de demo son los del README de la API.

5. Ver la telemetría:

   ```powershell
   kubectl port-forward -n health-authorizations-infra-dev svc/aspire-dashboard 18888
   ```

   Se abre en `http://localhost:18888`.

En la primera instalación, el job de migraciones puede fallar mientras SQL Server arranca. La Application de dev reintenta la sincronización con *backoff* hasta que la base de datos está lista.

Las imágenes de GHCR deben ser públicas. Si no lo son, agregue `GHCR_USER` y `GHCR_TOKEN` (con el permiso `read:packages`) a `.env.dev` y vuelva a ejecutar el paso 1.
