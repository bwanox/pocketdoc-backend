# Source/lockfile-driven build for the users-service CI prototype.
# NOT executed by the current review run; live mode stays disabled until this
# build is actually run and verified under resource-safe conditions.
# It requires npm registry access and a Prisma engine download for linux-musl.
FROM node:20-alpine AS build
WORKDIR /repo
COPY package.json package-lock.json ./
COPY packages/contracts ./packages/contracts
COPY apps/users-service ./apps/users-service
RUN npm ci --workspace users-service --include-workspace-root
RUN npm run build -w @outbib/contracts
RUN npm run build -w users-service
ENV DATABASE_URL=postgresql://placeholder@127.0.0.1:5432/placeholder
RUN ./node_modules/.bin/prisma generate --schema apps/users-service/prisma/schema.prisma
# Replace the workspace symlink with a real package so it survives the copy.
RUN rm -rf node_modules/@outbib/contracts \
 && mkdir -p node_modules/@outbib/contracts \
 && cp packages/contracts/package.json node_modules/@outbib/contracts/ \
 && cp -R packages/contracts/dist node_modules/@outbib/contracts/

FROM node:20-alpine
ENV NODE_ENV=production
WORKDIR /app
COPY --from=build /repo/node_modules ./node_modules
# Prisma generates into the app-level node_modules because of the schema output path.
COPY --from=build /repo/apps/users-service/node_modules/.prisma ./node_modules/.prisma
COPY --from=build /repo/apps/users-service/dist ./dist
# Schema and migrations for the in-cluster `prisma migrate deploy` Job.
COPY --from=build /repo/apps/users-service/prisma ./apps/users-service/prisma
COPY --from=build /repo/apps/users-service/package.json ./package.json
USER node
EXPOSE 3000
CMD ["node", "dist/main.js"]
