#!/usr/bin/env node
'use strict';

const fs = require('fs');
const path = require('path');

const INVENTORY = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'inventory.json'), 'utf8'));

const APP_NAMES = Object.keys(INVENTORY.included).filter((n) => INVENTORY.included[n].kind === 'app');
const INFRA_NAMES = Object.keys(INVENTORY.included).filter((n) => INVENTORY.included[n].kind === 'infra');
const ALL_NAMES = [...APP_NAMES, ...INFRA_NAMES];
const NS = INVENTORY.namespace;
const SECRET = INVENTORY.secretName;

const ALLOWED_KINDS = new Set(['Namespace', 'ConfigMap', 'Deployment', 'Service', 'NetworkPolicy', 'PersistentVolumeClaim']);
const ALLOWED_VOLUME_TYPES = new Set(['persistentVolumeClaim', 'configMap', 'emptyDir']);

const SECRET_KEYS = [
  'POSTGRES_PASSWORD',
  'JWT_SECRET',
  'JWT_REFRESH_SECRET',
  ...APP_NAMES.filter((n) => n !== 'api-gateway').map((n) => `${n.replace(/-service$/, '').toUpperCase().replace(/-/g, '_')}_DATABASE_URL`),
];

function flatten(doc) {
  return Array.isArray(doc.items) ? doc.items : [doc];
}

function selectorMatches(selector, labels) {
  const entries = Object.entries(selector || {});
  return entries.length > 0 && entries.every(([k, v]) => (labels || {})[k] === v);
}

function resolvesPort(ref, container, expected) {
  if (typeof ref === 'number') return ref === expected;
  const port = (container.ports || []).find((p) => p.name === ref);
  return !!port && port.containerPort === expected;
}

function resolvesAnyPort(ref, container) {
  if (typeof ref === 'number') return (container.ports || []).some((p) => p.containerPort === ref);
  return (container.ports || []).some((p) => p.name === ref);
}

function envMap(container) {
  const map = new Map();
  for (const e of container.env || []) map.set(e.name, e);
  return map;
}

function validate(items) {
  const errors = [];
  const fail = (msg) => errors.push(msg);
  const byKind = (kind) => items.filter((i) => i.kind === kind);
  const nameOf = (i) => `${i.kind}/${i.metadata && i.metadata.name}`;

  const namespaces = byKind('Namespace');
  const namespace = namespaces.find((n) => n.metadata.name === NS);
  if (!namespace) fail(`missing Namespace ${NS}`);
  if (namespace && namespace.metadata.labels?.['pod-security.kubernetes.io/enforce'] !== 'baseline') {
    fail(`Namespace ${NS} must enforce baseline Pod Security`);
  }

  for (const item of items) {
    if (!ALLOWED_KINDS.has(item.kind)) fail(`unexpected resource kind: ${nameOf(item)} (excluded/extra resources must not render)`);
    if (item.kind !== 'Namespace' && item.metadata?.namespace !== NS) {
      fail(`${nameOf(item)} is outside namespace ${NS}: ${item.metadata?.namespace}`);
    }
    if (item.kind === 'Namespace' && item.metadata?.name !== NS) {
      fail(`unexpected Namespace ${item.metadata?.name}`);
    }
  }

  const deployments = byKind('Deployment');
  const deployNames = deployments.map((d) => d.metadata.name).sort();
  const expectedDeploys = [...ALL_NAMES].sort();
  for (const n of expectedDeploys) if (!deployNames.includes(n)) fail(`missing Deployment ${n}`);
  for (const n of deployNames) if (!expectedDeploys.includes(n)) fail(`unexpected Deployment ${n} (not in inventory)`);

  const services = byKind('Service');
  const serviceNames = services.map((s) => s.metadata.name).sort();
  for (const n of expectedDeploys) if (!serviceNames.includes(n)) fail(`missing Service ${n}`);
  for (const n of serviceNames) if (!expectedDeploys.includes(n)) fail(`unexpected Service ${n}`);

  for (const d of deployments) {
    const name = d.metadata.name;
    const inv = INVENTORY.included[name];
    if (!inv) {
      fail(`Deployment/${name} is not in inventory`);
      continue;
    }
    const podSpec = d.spec?.template?.spec || {};
    const labels = d.spec?.template?.metadata?.labels || {};

    if (d.spec?.replicas !== 1) fail(`Deployment/${name} must have exactly 1 replica`);
    if (!selectorMatches(d.spec?.selector?.matchLabels, labels)) fail(`Deployment/${name} selector does not match its pod labels`);
    if (podSpec.automountServiceAccountToken !== false) fail(`Deployment/${name} must set automountServiceAccountToken: false`);
    if (podSpec.hostNetwork || podSpec.hostPID || podSpec.hostIPC) fail(`Deployment/${name} must not use host namespaces`);
    if ((podSpec.imagePullSecrets || []).length) fail(`Deployment/${name} must not use imagePullSecrets`);

    for (const v of podSpec.volumes || []) {
      const types = Object.keys(v).filter((k) => k !== 'name');
      const bad = types.filter((t) => !ALLOWED_VOLUME_TYPES.has(t));
      if (bad.length) fail(`Deployment/${name} volume ${v.name} uses disallowed type(s): ${bad.join(',')}`);
      if (v.hostPath) fail(`Deployment/${name} uses hostPath`);
    }

    if ((podSpec.containers || []).length !== 1) fail(`Deployment/${name} must have exactly one app container`);

    for (const c of [...(podSpec.initContainers || []), ...(podSpec.containers || [])]) {
      if (!c.image) fail(`Deployment/${name}/${c.name} has no image`);
      if (/:latest$/.test(c.image || '') || !/:[^/]+$/.test(c.image || '')) fail(`Deployment/${name}/${c.name} image must be tagged (not latest): ${c.image}`);
      if (c.imagePullPolicy === 'Always') fail(`Deployment/${name}/${c.name} must not pull Always`);
      if (!c.resources?.requests?.cpu || !c.resources?.requests?.memory) fail(`Deployment/${name}/${c.name} missing resource requests`);
      if (!c.resources?.limits?.cpu || !c.resources?.limits?.memory) fail(`Deployment/${name}/${c.name} missing resource limits`);
      if (c.securityContext?.privileged) fail(`Deployment/${name}/${c.name} is privileged`);
      if ((c.securityContext?.capabilities?.add || []).length) fail(`Deployment/${name}/${c.name} adds capabilities`);
      for (const p of c.ports || []) if (p.hostPort) fail(`Deployment/${name}/${c.name} uses hostPort`);
    }

    if (inv.kind === 'infra') {
      const c = podSpec.containers[0];
      if (c.image !== inv.image) fail(`Deployment/${name} image ${c.image} != inventory ${inv.image}`);
      continue;
    }

    const c = podSpec.containers.find((x) => x.name === name);
    if (!c) {
      fail(`Deployment/${name} has no container named ${name}`);
      continue;
    }
    if (c.image !== `outbib-demo-${name}:local`) fail(`Deployment/${name} image must be outbib-demo-${name}:local, got ${c.image}`);
    if (!(c.ports || []).some((p) => p.containerPort === inv.containerPort)) fail(`Deployment/${name} does not expose containerPort ${inv.containerPort}`);

    for (const probeName of ['startupProbe', 'readinessProbe', 'livenessProbe']) {
      const probe = c[probeName];
      if (!probe?.httpGet) {
        fail(`Deployment/${name} missing http ${probeName}`);
        continue;
      }
      if (probe.httpGet.path !== inv.healthPath) fail(`Deployment/${name} ${probeName} path ${probe.httpGet.path} != ${inv.healthPath}`);
      if (!resolvesPort(probe.httpGet.port, c, inv.containerPort)) fail(`Deployment/${name} ${probeName} port does not resolve to ${inv.containerPort}`);
    }

    const sc = c.securityContext || {};
    if (sc.allowPrivilegeEscalation !== false) fail(`Deployment/${name} must set allowPrivilegeEscalation: false`);
    if (sc.runAsNonRoot !== true) fail(`Deployment/${name} must set runAsNonRoot: true`);
    if (!(sc.capabilities?.drop || []).includes('ALL')) fail(`Deployment/${name} must drop ALL capabilities`);

    const initNames = (podSpec.initContainers || []).map((x) => x.name).sort();
    const expectedInit = inv.initWaits.map((w) => `wait-for-${w}`).sort();
    for (const n of expectedInit) if (!initNames.includes(n)) fail(`Deployment/${name} missing initContainer ${n}`);
    for (const n of initNames) if (!expectedInit.includes(n)) fail(`Deployment/${name} unexpected initContainer ${n}`);
    for (const ic of podSpec.initContainers || []) {
      const dep = ic.name.replace(/^wait-for-/, '');
      if (ic.image !== INVENTORY.included[dep]?.image) fail(`Deployment/${name} init ${ic.name} image ${ic.image} is not the real ${dep} image`);
    }

    const env = envMap(c);
    const envFrom = c.envFrom || [];
    if (envFrom.some((e) => e.secretRef)) fail(`Deployment/${name} must not import a whole Secret via envFrom`);
    for (const e of envFrom) {
      if (e.configMapRef && !byKind('ConfigMap').some((cm) => cm.metadata.name === e.configMapRef.name)) {
        fail(`Deployment/${name} references missing ConfigMap ${e.configMapRef.name}`);
      }
    }

    for (const [envName, entry] of env) {
      if (entry.valueFrom?.secretKeyRef) {
        if (entry.valueFrom.secretKeyRef.name !== SECRET) fail(`Deployment/${name} env ${envName} references Secret ${entry.valueFrom.secretKeyRef.name}, expected ${SECRET}`);
        if (!SECRET_KEYS.includes(entry.valueFrom.secretKeyRef.key)) fail(`Deployment/${name} env ${envName} references undeclared Secret key ${entry.valueFrom.secretKeyRef.key}`);
      } else if (entry.value !== undefined && /(SECRET|PASSWORD|TOKEN|API_KEY)/i.test(envName)) {
        fail(`Deployment/${name} env ${envName} must not hold a literal secret`);
      }
      if (envName === 'GOOGLE_MAPS_API_KEY' || envName === 'OPENROUTER_API_KEY') fail(`Deployment/${name} must not configure ${envName}`);
    }

    if (name !== 'api-gateway') {
      const dbKey = `${name.replace(/-service$/, '').toUpperCase().replace(/-/g, '_')}_DATABASE_URL`;
      const dbEnv = env.get('DATABASE_URL');
      if (dbEnv?.valueFrom?.secretKeyRef?.key !== dbKey) fail(`Deployment/${name} DATABASE_URL must come from Secret key ${dbKey}`);
    }

    if (name === 'api-gateway') {
      for (const target of inv.routesTo) {
        const urlName = `${target.replace(/-service$/, '').toUpperCase().replace(/-/g, '_')}_URL`;
        const expected = `http://${target}:3000`;
        const actual = env.get(urlName)?.value;
        if (actual !== expected) fail(`api-gateway ${urlName} is ${actual}, expected ${expected}`);
      }
      if (env.get('AI_URL')?.value !== INVENTORY.closedLoopbackUrl) fail(`api-gateway AI_URL must fail closed to ${INVENTORY.closedLoopbackUrl}`);
      if (env.get('EMERGENCIES_URL')?.value !== INVENTORY.closedLoopbackUrl) fail(`api-gateway EMERGENCIES_URL must fail closed to ${INVENTORY.closedLoopbackUrl}`);
    }
  }

  for (const s of services) {
    const name = s.metadata.name;
    const inv = INVENTORY.included[name];
    if (!inv) {
      fail(`Service/${name} is not in inventory`);
      continue;
    }
    if (s.spec?.type && s.spec.type !== 'ClusterIP') fail(`Service/${name} type ${s.spec.type} is not allowed (no NodePort/LoadBalancer/ExternalName)`);
    const selector = s.spec?.selector;
    const matches = deployments.filter((d) => selectorMatches(selector, d.spec?.template?.metadata?.labels));
    if (matches.length !== 1) {
      fail(`Service/${name} selector matches ${matches.length} Deployments, expected 1`);
      continue;
    }
    const target = matches[0].spec.template.spec.containers[0];
    if (!(s.spec.ports || []).some((p) => p.port === inv.servicePort && resolvesPort(p.targetPort, target, inv.containerPort))) {
      fail(`Service/${name} has no port ${inv.servicePort} targeting ${target.name}:${inv.containerPort}`);
    }
    for (const p of s.spec.ports || []) {
      if (!resolvesAnyPort(p.targetPort, target)) fail(`Service/${name} port ${p.port} targetPort does not resolve to a ${target.name} container port`);
    }
  }

  const referencedSecretKeys = new Set();
  for (const d of deployments) {
    for (const c of d.spec?.template?.spec?.containers || []) {
      for (const e of c.env || []) {
        if (e.valueFrom?.secretKeyRef) referencedSecretKeys.add(e.valueFrom.secretKeyRef.key);
      }
    }
  }
  for (const key of SECRET_KEYS) {
    if (!referencedSecretKeys.has(key)) fail(`Secret key ${key} is declared in the demo contract but never referenced`);
  }

  const configMaps = byKind('ConfigMap');
  const config = configMaps.find((cm) => cm.metadata.name === 'outbib-demo-config');
  const init = configMaps.find((cm) => cm.metadata.name === 'outbib-demo-postgres-init');
  if (!config) fail('missing ConfigMap outbib-demo-config');
  if (!init) fail('missing ConfigMap outbib-demo-postgres-init');
  if (configMaps.length !== 2) fail(`expected exactly 2 ConfigMaps, got ${configMaps.length}`);
  if (config) {
    const data = config.data || {};
    if (data.CORS_ORIGIN !== INVENTORY.gatewayOrigin) fail(`CORS_ORIGIN must be ${INVENTORY.gatewayOrigin}`);
    if (data.NATS_URL !== 'nats://nats:4222') fail('NATS_URL mismatch');
    if (data.REDIS_URL !== 'redis://redis:6379') fail('REDIS_URL mismatch');
    if (data.DOCTORS_READ_ONLY !== 'true') fail('DOCTORS_READ_ONLY must be true');
    if (data.SCHEDULER_DISABLED !== 'true') fail('SCHEDULER_DISABLED must be true');
    for (const key of Object.keys(data)) {
      if (/(SECRET|PASSWORD|TOKEN|API_KEY)/i.test(key)) fail(`ConfigMap must not contain secret-like key ${key}`);
    }
  }
  if (init) {
    const script = Object.values(init.data || {}).join('\n');
    for (const db of ['auth', 'users', 'reminders', 'doctors', 'pharmacies']) {
      if (!script.includes(`CREATE DATABASE outbib_${db}`)) fail(`postgres init is missing outbib_${db}`);
    }
    for (const db of ['ai', 'emergencies']) {
      if (script.includes(`CREATE DATABASE outbib_${db}`)) fail(`postgres init must not create excluded outbib_${db}`);
    }
  }

  const policies = byKind('NetworkPolicy');
  const deny = policies.find((p) => p.metadata.name === 'default-deny-egress');
  if (!deny) fail('missing default-deny-egress NetworkPolicy');
  if (deny) {
    if (!(deny.spec?.policyTypes || []).includes('Egress')) fail('default-deny-egress must include Egress');
    if ((deny.spec?.egress || []).length) fail('default-deny-egress must not allow egress rules');
    if (Object.keys(deny.spec?.podSelector || {}).length) fail('default-deny-egress must select all pods');
  }
  const dns = policies.find((p) => p.metadata.name === 'allow-dns-egress');
  if (!dns) fail('missing allow-dns-egress NetworkPolicy');
  if (dns && !(dns.spec?.egress || []).some((r) => (r.ports || []).some((p) => p.port === 53))) fail('allow-dns-egress must allow port 53');
  const intra = policies.find((p) => p.metadata.name === 'allow-intra-namespace-egress');
  if (!intra) fail('missing allow-intra-namespace-egress NetworkPolicy');
  if (intra && !(intra.spec?.egress || []).some((r) => (r.to || []).some((t) => t.podSelector))) fail('allow-intra-namespace-egress must target namespace pods');
  for (const p of policies) {
    if ((p.spec?.policyTypes || []).includes('Ingress')) fail(`NetworkPolicy ${p.metadata.name} declares Ingress; this can break port-forward depending on CNI`);
  }

  const pvcs = byKind('PersistentVolumeClaim');
  if (pvcs.length !== 1 || pvcs[0].metadata.name !== 'postgres-data') fail('only the postgres-data PVC is allowed');
  if (pvcs[0]) {
    if (pvcs[0].spec?.resources?.requests?.storage !== '2Gi') fail('postgres-data PVC must request 2Gi');
    if (!(pvcs[0].spec?.accessModes || []).includes('ReadWriteOnce')) fail('postgres-data PVC must be ReadWriteOnce');
  }

  if (byKind('Secret').length) fail('demo must not render Secret objects (created out of band)');
  for (const d of deployments) {
    for (const v of d.spec?.template?.spec?.volumes || []) {
      if (v.configMap && !configMaps.some((cm) => cm.metadata.name === v.configMap.name)) fail(`Deployment/${d.metadata.name} references missing ConfigMap volume ${v.configMap.name}`);
      if (v.persistentVolumeClaim && !pvcs.some((p) => p.metadata.name === v.persistentVolumeClaim.claimName)) fail(`Deployment/${d.metadata.name} references missing PVC ${v.persistentVolumeClaim.claimName}`);
    }
  }

  return errors;
}

function expectFailure(items, label, mutate) {
  const clone = structuredClone(items);
  mutate(clone);
  if (validate(clone).length === 0) throw new Error(`self-test did not catch: ${label}`);
}

function selfTest(items) {
  const deploy = (list, name) => list.find((i) => i.kind === 'Deployment' && i.metadata.name === name);
  const service = (list, name) => list.find((i) => i.kind === 'Service' && i.metadata.name === name);

  expectFailure(items, 'NodePort service', (l) => { service(l, 'api-gateway').spec.type = 'NodePort'; });
  expectFailure(items, 'missing readiness probe', (l) => { delete deploy(l, 'auth-service').spec.template.spec.containers[0].readinessProbe; });
  expectFailure(items, 'secret in ConfigMap', (l) => { l.find((i) => i.kind === 'ConfigMap' && i.metadata.name === 'outbib-demo-config').data.OPENROUTER_API_KEY = 'x'; });
  expectFailure(items, 'excluded deployment rendered', (l) => {
    const extra = structuredClone(deploy(l, 'api-gateway'));
    extra.metadata.name = 'ai-service';
    extra.spec.selector.matchLabels.app = 'ai-service';
    extra.spec.template.metadata.labels.app = 'ai-service';
    l.push(extra);
  });
  expectFailure(items, 'gateway URL to external host', (l) => {
    deploy(l, 'api-gateway').spec.template.spec.containers[0].env.find((e) => e.name === 'AUTH_URL').value = 'http://example.com:3000';
  });
  expectFailure(items, 'privileged container', (l) => { deploy(l, 'postgres').spec.template.spec.containers[0].securityContext = { privileged: true }; });
  expectFailure(items, 'wrong probe path', (l) => { deploy(l, 'users-service').spec.template.spec.containers[0].readinessProbe.httpGet.path = '/healthz'; });
  expectFailure(items, 'hostPath volume', (l) => { deploy(l, 'api-gateway').spec.template.spec.volumes = [{ name: 'x', hostPath: { path: '/' } }]; });

  console.log('PASS validator self-test (8 deliberate violations were all rejected)');
}

module.exports = { validate };

if (require.main === module) {
  const file = process.argv[2];
  if (!file) {
    console.error('usage: node validate-demo.cjs <rendered.json> [--self-test]');
    process.exit(2);
  }
  const items = flatten(JSON.parse(fs.readFileSync(file, 'utf8')));
  const errors = validate(items);
  if (errors.length) {
    console.error(`FAIL demo manifest validation (${errors.length} error(s))`);
    for (const e of errors) console.error(` - ${e}`);
    process.exit(1);
  }
  console.log(`PASS demo manifest validation (${items.length} resources, namespace ${NS})`);
  if (process.argv.includes('--self-test')) selfTest(items);
}
