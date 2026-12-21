#!/usr/bin/env node
'use strict';

const fs = require('fs');

const NS = 'outbib-minimal-selftest';
const APPS = ['api-gateway', 'auth-service', 'users-service'];
const INFRA = ['postgres'];
const ALL = [...APPS, ...INFRA];
const ALLOWED_KINDS = new Set(['Namespace', 'ConfigMap', 'Deployment', 'Service', 'NetworkPolicy', 'ResourceQuota', 'LimitRange']);

function flatten(doc) {
  return Array.isArray(doc.items) ? doc.items : [doc];
}

function validate(items) {
  const errors = [];
  const fail = (m) => errors.push(m);
  const byKind = (k) => items.filter((i) => i.kind === k);
  const nameOf = (i) => `${i.kind}/${i.metadata?.name}`;

  for (const item of items) {
    if (!ALLOWED_KINDS.has(item.kind)) fail(`unexpected kind ${nameOf(item)}`);
    if (item.kind !== 'Namespace' && item.metadata?.namespace !== NS) fail(`${nameOf(item)} is outside ${NS}`);
  }

  const ns = byKind('Namespace').find((n) => n.metadata.name === NS);
  if (!ns) fail(`missing Namespace ${NS}`);
  if (ns) {
    const labels = ns.metadata.labels || {};
    if (labels['outbib.dev/managed-by'] !== 'outbib-minimal-slice') fail('namespace missing managed-by label');
    if (labels['outbib.dev/run-id'] !== 'selftest-run') fail('namespace missing run-id label');
  }

  const deployments = byKind('Deployment');
  const deployNames = deployments.map((d) => d.metadata.name).sort();
  if (deployNames.join(',') !== [...ALL].sort().join(',')) fail(`unexpected Deployment set: ${deployNames.join(',')}`);

  const services = byKind('Service');
  const serviceNames = services.map((s) => s.metadata.name).sort();
  if (serviceNames.join(',') !== [...ALL].sort().join(',')) fail(`unexpected Service set: ${serviceNames.join(',')}`);
  for (const s of services) {
    if (s.spec?.type && s.spec.type !== 'ClusterIP') fail(`Service/${s.metadata.name} type ${s.spec.type} is not ClusterIP`);
  }

  const resolved = (ref, container) => {
    if (typeof ref === 'number') return (container.ports || []).some((p) => p.containerPort === ref);
    return (container.ports || []).some((p) => p.name === ref);
  };

  for (const d of deployments) {
    const name = d.metadata.name;
    const spec = d.spec?.template?.spec || {};
    const c = (spec.containers || [])[0];
    if (!c) { fail(`Deployment/${name} has no container`); continue; }
    if (d.spec?.replicas !== 1) fail(`Deployment/${name} must have 1 replica`);
    if (spec.automountServiceAccountToken !== false) fail(`Deployment/${name} must disable token automount`);
    if (spec.hostNetwork || spec.hostPID || spec.hostIPC) fail(`Deployment/${name} uses host namespaces`);
    for (const v of spec.volumes || []) {
      const type = Object.keys(v).find((k) => k !== 'name');
      if (!['emptyDir', 'configMap'].includes(type)) fail(`Deployment/${name} volume type ${type} not allowed`);
    }
    if (!/^[^\s]+@sha256:[0-9a-f]{64}$/.test(c.image || '') || /:/.test((c.image.split('@')[0]).split('/').pop())) {
      fail(`Deployment/${name} image must be an immutable digest reference: ${c.image}`);
    }
    if (!c.resources?.requests?.memory || !c.resources?.limits?.memory || !c.resources?.requests?.cpu || !c.resources?.limits?.cpu) {
      fail(`Deployment/${name} missing per-pod CPU/memory bounds`);
    }
    if (c.securityContext?.privileged) fail(`Deployment/${name} is privileged`);

    if (INFRA.includes(name)) continue;
    for (const probeName of ['startupProbe', 'readinessProbe', 'livenessProbe']) {
      const probe = c[probeName];
      if (!probe?.httpGet) { fail(`Deployment/${name} missing http ${probeName}`); continue; }
      if (probe.httpGet.path !== '/health') fail(`Deployment/${name} ${probeName} must use /health`);
      if (!resolved(probe.httpGet.port, c)) fail(`Deployment/${name} ${probeName} port does not resolve`);
    }
    for (const e of c.envFrom || []) {
      if (e.secretRef) fail(`Deployment/${name} imports a whole Secret`);
    }
    for (const e of c.env || []) {
      if (e.valueFrom?.secretKeyRef && e.valueFrom.secretKeyRef.name !== 'outbib-minimal-secrets') fail(`Deployment/${name} env ${e.name} references an unexpected Secret`);
      if (e.value !== undefined && /(SECRET|PASSWORD|TOKEN|API_KEY)/i.test(e.name)) fail(`Deployment/${name} env ${e.name} holds a literal secret`);
    }
  }

  const gateway = deployments.find((d) => d.metadata.name === 'api-gateway');
  if (gateway) {
    const env = new Map((gateway.spec.template.spec.containers[0].env || []).map((e) => [e.name, e.value]));
    if (env.get('AUTH_URL') !== 'http://auth-service:3000') fail('gateway AUTH_URL mismatch');
    if (env.get('USERS_URL') !== 'http://users-service:3000') fail('gateway USERS_URL mismatch');
    for (const key of ['DOCTORS_URL', 'PHARMACIES_URL', 'REMINDERS_URL', 'EMERGENCIES_URL', 'AI_URL']) {
      if (env.get(key) !== 'http://127.0.0.1:1') fail(`gateway ${key} must fail closed to loopback`);
    }
  }

  const config = byKind('ConfigMap').find((c) => c.metadata.name === 'outbib-minimal-config');
  if (!config) fail('missing outbib-minimal-config');
  if (config && config.data?.NATS_DISABLED !== 'true') fail('NATS_DISABLED must be true in this slice');
  for (const cm of byKind('ConfigMap')) {
    for (const key of Object.keys(cm.data || {})) {
      if (/(SECRET|PASSWORD|TOKEN|API_KEY)/i.test(key)) fail(`ConfigMap ${cm.metadata.name} has secret-like key ${key}`);
    }
  }

  const quota = byKind('ResourceQuota')[0];
  if (!quota) fail('missing ResourceQuota');
  if (quota) {
    const hard = quota.spec?.hard || {};
    if (hard['requests.memory'] !== '768Mi') fail('quota requests.memory must be 768Mi');
    if (hard['limits.memory'] !== '1536Mi') fail('quota limits.memory must be 1536Mi');
    if (!hard.pods) fail('quota must cap pods');
  }
  if (!byKind('LimitRange').length) fail('missing LimitRange');

  const policies = byKind('NetworkPolicy');
  const denyAll = policies.find((p) => p.metadata.name === 'default-deny-all');
  if (!denyAll) fail('missing default-deny-all NetworkPolicy');
  if (denyAll) {
    const types = denyAll.spec?.policyTypes || [];
    if (!types.includes('Ingress') || !types.includes('Egress')) fail('default-deny-all must cover Ingress and Egress');
    if (Object.keys(denyAll.spec?.podSelector || {}).length) fail('default-deny-all must select all pods');
  }
  for (const required of ['allow-dns-egress', 'allow-postgres-ingress', 'allow-auth-ingress', 'allow-users-ingress', 'allow-auth-users-egress-to-postgres', 'allow-gateway-egress']) {
    if (!policies.some((p) => p.metadata.name === required)) fail(`missing narrow NetworkPolicy ${required}`);
  }
  for (const p of policies) {
    for (const rule of p.spec?.ingress || []) {
      for (const peer of rule.from || []) if (!Object.keys(peer).length) fail(`${p.metadata.name} allows all ingress`);
    }
    for (const rule of p.spec?.egress || []) {
      for (const peer of rule.to || []) {
        if (!Object.keys(peer).length) fail(`${p.metadata.name} allows all egress`);
        if (peer.ipBlock) fail(`${p.metadata.name} allows external ipBlock egress`);
      }
    }
  }

  if (byKind('Secret').length) fail('Secret must not be rendered');
  if (byKind('PersistentVolumeClaim').length) fail('persistent storage is not part of this ephemeral fixture');

  return errors;
}

function selfTest(items) {
  const cases = [
    ['NodePort', (l) => { l.find((i) => i.kind === 'Service' && i.metadata.name === 'api-gateway').spec.type = 'NodePort'; }],
    ['missing probe', (l) => { delete l.find((i) => i.kind === 'Deployment' && i.metadata.name === 'auth-service').spec.template.spec.containers[0].readinessProbe; }],
    ['excluded deployment', (l) => { l.push({ ...structuredClone(l.find((i) => i.kind === 'Deployment')), metadata: { name: 'nats', namespace: NS } }); }],
    ['foreign namespace', (l) => { l.find((i) => i.kind === 'Deployment').metadata.namespace = 'default'; }],
    ['quota removed', (l) => { const i = l.findIndex((x) => x.kind === 'ResourceQuota'); l.splice(i, 1); }],
    ['allow-all egress', (l) => { l.find((i) => i.kind === 'NetworkPolicy' && i.metadata.name === 'allow-dns-egress').spec.egress.push({ to: [{}] }); }],
  ];
  for (const [label, mutate] of cases) {
    const clone = structuredClone(items);
    mutate(clone);
    if (validate(clone).length === 0) throw new Error(`self-test did not catch: ${label}`);
  }
  console.log(`PASS minimal slice validator self-test (${cases.length} violations rejected)`);
}

module.exports = { validate };

if (require.main === module) {
  const file = process.argv[2];
  if (!file) {
    console.error('usage: node validate-slice.cjs <rendered.json> [--self-test]');
    process.exit(2);
  }
  const items = flatten(JSON.parse(fs.readFileSync(file, 'utf8')));
  const errors = validate(items);
  if (errors.length) {
    console.error(`FAIL minimal slice validation (${errors.length} error(s))`);
    for (const e of errors) console.error(` - ${e}`);
    process.exit(1);
  }
  console.log(`PASS minimal slice validation (${items.length} resources, namespace ${NS})`);
  if (process.argv.includes('--self-test')) selfTest(items);
}
