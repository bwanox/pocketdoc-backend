# Manifest emitters for the one-service kind CD demonstration.
# Pure text generation: sourced by the offline validator and by the
# workflow-only live driver. Nothing here contacts a cluster.
# The caller sets: NAMESPACE RUN_ID PG_NAME PG_SECRET APP_SECRET APP_NAME
#                   MIGRATE_JOB CLIENT_NAME DB_NAME DB_ROLE IMAGE PG_IMAGE ROOT

namespace_manifest() {
  cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $NAMESPACE
  labels:
    outbib.dev/managed-by: outbib-kind-cd
    outbib.dev/run-id: "$RUN_ID"
EOF
}

postgres_secret_manifest() {
  cat <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $PG_SECRET
  namespace: $NAMESPACE
  labels:
    outbib.dev/managed-by: outbib-kind-cd
    outbib.dev/run-id: "$RUN_ID"
type: Opaque
stringData:
  POSTGRES_PASSWORD: "$1"
EOF
}

postgres_manifest() {
  cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $PG_NAME
  namespace: $NAMESPACE
  labels:
    app: $PG_NAME
    outbib.dev/managed-by: outbib-kind-cd
    outbib.dev/run-id: "$RUN_ID"
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: $PG_NAME
  template:
    metadata:
      labels:
        app: $PG_NAME
        outbib.dev/managed-by: outbib-kind-cd
        outbib.dev/run-id: "$RUN_ID"
    spec:
      automountServiceAccountToken: false
      containers:
        - name: postgres
          image: $PG_IMAGE
          imagePullPolicy: IfNotPresent
          ports:
            - name: postgres
              containerPort: 5432
          env:
            - name: POSTGRES_USER
              value: outbib
            - name: POSTGRES_DB
              value: postgres
            - name: POSTGRES_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: $PG_SECRET
                  key: POSTGRES_PASSWORD
            - name: PGDATA
              value: /var/lib/postgresql/data/pgdata
          readinessProbe:
            exec:
              command: ["pg_isready", "-h", "127.0.0.1", "-U", "outbib", "-d", "postgres"]
            initialDelaySeconds: 5
            periodSeconds: 5
            timeoutSeconds: 3
            failureThreshold: 12
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 512Mi
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql/data
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: $PG_NAME
  namespace: $NAMESPACE
  labels:
    app: $PG_NAME
    outbib.dev/managed-by: outbib-kind-cd
    outbib.dev/run-id: "$RUN_ID"
spec:
  type: ClusterIP
  selector:
    app: $PG_NAME
  ports:
    - name: postgres
      port: 5432
      targetPort: 5432
EOF
}

app_secret_manifest() {
  cat <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $APP_SECRET
  namespace: $NAMESPACE
  labels:
    outbib.dev/managed-by: outbib-kind-cd
    outbib.dev/run-id: "$RUN_ID"
type: Opaque
stringData:
  DATABASE_URL: "postgresql://$DB_ROLE:$1@$PG_NAME:5432/$DB_NAME?schema=public"
  JWT_SECRET: "$2"
EOF
}

migration_job_manifest() {
  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $MIGRATE_JOB
  namespace: $NAMESPACE
  labels:
    outbib.dev/managed-by: outbib-kind-cd
    outbib.dev/run-id: "$RUN_ID"
spec:
  backoffLimit: 1
  activeDeadlineSeconds: 300
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels:
        app: $MIGRATE_JOB
        outbib.dev/managed-by: outbib-kind-cd
        outbib.dev/run-id: "$RUN_ID"
    spec:
      automountServiceAccountToken: false
      restartPolicy: Never
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: migrate
          image: $IMAGE
          imagePullPolicy: Never
          command: ["/app/node_modules/.bin/prisma", "migrate", "deploy", "--schema", "/app/apps/users-service/prisma/schema.prisma"]
          env:
            - name: DATABASE_URL
              valueFrom:
                secretKeyRef:
                  name: $APP_SECRET
                  key: DATABASE_URL
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 512Mi
          securityContext:
            allowPrivilegeEscalation: false
            runAsNonRoot: true
            runAsUser: 1000
            capabilities:
              drop: ["ALL"]
EOF
}

# Distinct client pod: runs the same source-built image and holds only the JWT
# secret, so the smoke test reaches the ClusterIP Service from another pod.
client_pod_manifest() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $CLIENT_NAME
  namespace: $NAMESPACE
  labels:
    app: $CLIENT_NAME
    outbib.dev/managed-by: outbib-kind-cd
    outbib.dev/run-id: "$RUN_ID"
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: client
      image: $IMAGE
      imagePullPolicy: Never
      command: ["sleep", "3600"]
      env:
        - name: JWT_SECRET
          valueFrom:
            secretKeyRef:
              name: $APP_SECRET
              key: JWT_SECRET
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          cpu: 200m
          memory: 160Mi
      securityContext:
        allowPrivilegeEscalation: false
        runAsNonRoot: true
        runAsUser: 1000
        capabilities:
          drop: ["ALL"]
EOF
}

app_manifest() {
  sed -e "s|__IMAGE__|$IMAGE|g" \
      -e "s|__SECRET__|$APP_SECRET|g" \
      -e "s|__NAME__|$APP_NAME|g" \
      -e "s|__RUN_ID__|$RUN_ID|g" \
      -e "s|__NAMESPACE__|$NAMESPACE|g" \
      -e "s|__PG_SECRET__|$PG_SECRET|g" \
      "$ROOT/k8s/prototype/users-service.yaml"
}
