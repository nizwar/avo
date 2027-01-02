#!/usr/bin/env node
// Builds the static website into dist/: every page in English and Indonesian
// from src/pages, wording from src/i18n, links and switches from
// site.config.mjs. No dependencies; Node 22 or later.
//
//   node tools/build.mjs [--strict] [--out DIR] [--site-url URL] [--fonts SET] [--quiet]
//
// --strict fails while site.config.mjs still has placeholders (used before
// deploying). The template language is tiny:
//   {{t:key}}   text from the dictionary (may contain HTML)
//   {{a:key}}   the same, as a plain attribute value
//   {{v:name}}  a page variable, escaped
//   {{h:name}}  HTML built here from the configuration
//   {{p:name|alt.key|sizes|flags}}  a screenshot as <picture> (AVIF, WebP, JPEG)
//               from PICTURES, with its alt text from the dictionary, a
//               `sizes` preset from SIZES and flags: eager (the first screen's
//               picture: high priority, not lazy) or decor (empty alt)
//   {{> name}}  a partial from src/partials

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { cp, mkdir, readFile, readdir, rename, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

export const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const LANGS = ['en', 'id'];
const PLACEHOLDER = /OWNER|TODO|example\.(org|com)/;

// Typeface sets: site.config.mjs `fonts` picks one (by name or letter). Only
// the chosen set's files are published; its CSS (src/assets/css/fonts/) is
// appended to site.css, where it overrides the --font-* variables.
export const FONT_SETS = {
  'hubot-mona': { letter: 'A', label: 'Hubot Sans + Mona Sans + Mona Sans Mono', families: ['hubot-sans', 'mona-sans', 'mona-sans-mono'], preload: ['hubot-sans/hubot-sans.woff2', 'mona-sans/mona-sans.woff2'] },
  geist: { letter: 'B', label: 'Geist + Geist Mono', families: ['geist', 'geist-mono'], preload: ['geist/geist.woff2'] },
  archivo: { letter: 'C', label: 'Archivo (wide headings) + JetBrains Mono', families: ['archivo', 'jetbrains-mono'], preload: ['archivo/archivo.woff2'] },
  jakarta: { letter: 'D', label: 'Plus Jakarta Sans + JetBrains Mono', families: ['plus-jakarta-sans', 'jetbrains-mono'], preload: ['plus-jakarta-sans/plus-jakarta-sans.woff2'] },
};

export function fontSetName(value) {
  const key = String(value ?? 'hubot-mona');
  if (FONT_SETS[key]) return key;
  const byLetter = Object.entries(FONT_SETS).find(([, set]) => set.letter === key.toUpperCase());
  if (byLetter) return byLetter[0];
  throw new Error(`site.config.mjs: fonts must be one of ${Object.entries(FONT_SETS).map(([k, v]) => `'${k}' (${v.letter})`).join(', ')}`);
}

// `og`: the social preview image, assets/img/og/<og>-<lang>.jpg (tools/og-image.html), and its description.
const PAGES = [
  { id: 'home', template: 'index.html', paths: { en: '', id: 'id/' }, title: 'meta.homeTitle', ogTitle: 'meta.homeOgTitle', description: 'meta.homeDescription',
    og: 'og', ogAlt: 'meta.ogAlt' },
  { id: 'hub', template: 'hub.html', paths: { en: 'hub/', id: 'id/hub/' }, title: 'meta.hubTitle', ogTitle: 'meta.hubOgTitle', description: 'meta.hubDescription',
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  // Avo's own policies (`avo`: the slug; `legal`: the policy's text, src/<legal>.json).
  { id: 'avo-terms', template: 'avo-legal.html', avo: 'terms', legal: 'avo/terms', paths: { en: 'terms/', id: 'id/terms/' }, title: 'meta.avoTermsTitle', description: 'meta.avoTermsDescription',
    og: 'og', ogAlt: 'meta.ogAlt' },
  { id: 'avo-privacy', template: 'avo-legal.html', avo: 'privacy', legal: 'avo/privacy', paths: { en: 'privacy/', id: 'id/privacy/' }, title: 'meta.avoPrivacyTitle', description: 'meta.avoPrivacyDescription',
    og: 'og', ogAlt: 'meta.ogAlt' },
  // Avo Hub's pricing and policies (`hub`: the slug under /hub/; `legal`: the policy's text, src/<legal>.json).
  { id: 'hub-pricing', template: 'hub-pricing.html', hub: 'pricing', paths: { en: 'hub/pricing/', id: 'id/hub/pricing/' }, title: 'meta.hubPricingTitle', description: 'meta.hubPricingDescription',
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  { id: 'hub-terms', template: 'hub-legal.html', hub: 'terms', legal: 'hub/terms', paths: { en: 'hub/terms/', id: 'id/hub/terms/' }, title: 'meta.hubTermsTitle', description: 'meta.hubTermsDescription',
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  { id: 'hub-privacy', template: 'hub-legal.html', hub: 'privacy', legal: 'hub/privacy', paths: { en: 'hub/privacy/', id: 'id/hub/privacy/' }, title: 'meta.hubPrivacyTitle', description: 'meta.hubPrivacyDescription',
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  { id: 'hub-refunds', template: 'hub-legal.html', hub: 'refunds', legal: 'hub/refunds', paths: { en: 'hub/refunds/', id: 'id/hub/refunds/' }, title: 'meta.hubRefundsTitle', description: 'meta.hubRefundsDescription',
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  // Guides: one page for one thing people search for (`guide`: the app it is about; `text`: its words, pictures and
  // dates, src/guides/<text>.json; `token`: its address inside any text, as {lightGuide}).
  { id: 'guide-light', guide: 'avo', text: 'lightweight-android-emulator', token: 'lightGuide', template: 'guide.html', paths: { en: 'lightweight-android-emulator-mac/', id: 'id/emulator-android-ringan-mac/' },
    og: 'og', ogAlt: 'meta.ogAlt' },
  { id: 'guide-bluestacks', guide: 'avo', text: 'bluestacks-alternative', token: 'bluestacksGuide', template: 'guide.html', paths: { en: 'bluestacks-alternative-mac/', id: 'id/alternatif-bluestacks-mac/' },
    og: 'og', ogAlt: 'meta.ogAlt' },
  { id: 'guide-apps', guide: 'avo', text: 'run-android-apps', token: 'appsGuide', template: 'guide.html', paths: { en: 'run-android-apps-on-mac/', id: 'id/menjalankan-aplikasi-android-di-mac/' },
    og: 'og', ogAlt: 'meta.ogAlt' },
  { id: 'guide-control', guide: 'hub', text: 'control-android', token: 'controlGuide', template: 'guide.html', paths: { en: 'hub/control-android-from-mac/', id: 'id/hub/kontrol-hp-android-dari-mac/' },
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  { id: 'guide-display', guide: 'hub', text: 'second-display', token: 'displayGuide', template: 'guide.html', paths: { en: 'hub/android-tablet-as-mac-monitor/', id: 'id/hub/tablet-android-jadi-monitor-mac/' },
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  { id: 'guide-scrcpy', guide: 'hub', text: 'scrcpy', token: 'scrcpyGuide', template: 'guide.html', paths: { en: 'hub/scrcpy-mac/', id: 'id/hub/scrcpy-di-mac/' },
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  { id: 'guide-notifications', guide: 'hub', text: 'android-notifications', token: 'notificationsGuide', template: 'guide.html', paths: { en: 'hub/android-notifications-on-mac/', id: 'id/hub/notifikasi-android-di-mac/' },
    og: 'og-hub', ogAlt: 'meta.hubOgAlt' },
  { id: '404', template: '404.html', paths: { en: '404.html' }, title: 'meta.notFoundTitle', description: 'meta.homeDescription',
    og: 'og', ogAlt: 'meta.ogAlt' },
];

/** Avo Hub's pricing and policy pages, in the order every list of them shows. */
export const HUB_PAGES = ['pricing', 'terms', 'privacy', 'refunds'];
/** Avo's own policy pages (/terms/, /privacy/), apart from Avo Hub's. */
export const AVO_PAGES = ['terms', 'privacy'];
/**
 * A policy's text: src/<name>.json (Avo's in src/avo/, Avo Hub's in src/hub/),
 * { en, id } each { title, lead, sections: [{ heading, body: [paragraph | [item]] }] }.
 */
export const LEGAL = PAGES.filter((page) => page.legal).map((page) => page.legal);
/** The guides, each { id, guide, text, token, paths }, in the order every list of them shows. */
export const GUIDES = PAGES.filter((page) => page.guide);

// The day a page last changed, for the sitemap: the newest commit touching
// what the page is built from (git's committer date), or today outside git.
function lastChanged(files) {
  try {
    const date = execFileSync('git', ['log', '-1', '--format=%cs', '--', ...files], { cwd: ROOT, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
    if (/^\d{4}-\d{2}-\d{2}$/.test(date)) return date;
  } catch {}
  return new Date().toISOString().slice(0, 10);
}

// Screenshots in src/assets/img/screens/<file>-<width>.{avif,webp,jpg}: Avo's
// own windows, Avo Hub's (rendered by its snapshot tests, with sample data),
// and the disk image's background. `width`/`height` are the largest file's.
export const PICTURES = {
  library: { widths: [640, 1080], width: 1080, height: 760 },
  'game-play': { widths: [640, 1309], width: 1309, height: 770 },
  'game-keys': { widths: [640, 1309], width: 1309, height: 770 },
  'settings-android': { widths: [640, 955], width: 955, height: 662 },
  'settings-graphics': { widths: [640, 955], width: 955, height: 662 },
  'settings-privacy': { widths: [640, 955], width: 955, height: 662 },
  'settings-google': { widths: [640, 955], width: 955, height: 662 },
  'hub-overview': { widths: [640, 1200], width: 1200, height: 724 },
  'hub-notifications': { widths: [640, 936], width: 936, height: 724 },
  'hub-messages': { widths: [640, 1200], width: 1200, height: 724 },
  'hub-calls': { widths: [640, 1200], width: 1200, height: 724 },
  'hub-files': { widths: [640, 1200], width: 1200, height: 724 },
  'hub-readiness': { widths: [640, 1200], width: 1200, height: 724 },
  'hub-menubar': { widths: [320], width: 320, height: 318 },
  // Game Link and Joystick, the phone app's own rendering over a drawn game (tools/game-scene.html).
  // Avo Hub's own windows on a drawn Mac and tablet (tools/display-scene.html).
  'hub-display': { widths: [640, 1600], width: 1600, height: 900 },
  'hub-game-link': { widths: [640, 1600], width: 1600, height: 720 },
  'hub-game-mac': { widths: [640, 1280], width: 1280, height: 720 },
  'hub-joystick': { widths: [640, 1200], width: 1200, height: 540 },
  dmg: { widths: [640, 1280], width: 1280, height: 960 },
};

// How wide each picture shows, for the browser to pick a file (site.css).
const SIZES = {
  hero: '(max-width: 1099px) calc(100vw - 32px), min(44vw, 760px)',
  half: '(max-width: 899px) calc(100vw - 32px), 44vw',
  story: '(max-width: 899px) calc(100vw - 32px), 52vw',
  teaser: '(max-width: 899px) calc(100vw - 32px), 50vw',
  index: '(max-width: 899px) calc(100vw - 32px), 54vw',
  play: '(max-width: 899px) calc(100vw - 74px), min(50vw, 780px)',
  playMac: '(max-width: 899px) calc(80vw - 64px), min(27vw, 440px)',
  menu: '280px',
  guide: '(max-width: 999px) calc(100vw - 64px), min(46vw, 720px)',
  guideShot: '(max-width: 1000px) calc(100vw - 32px), min(62vw, 960px)',
  dmg: '(max-width: 899px) calc(100vw - 32px), 560px',
};

// ------------------------------------------------------------------ helpers

// Every attribute in the templates is double-quoted, so ' needs no escaping.
const escapeHtml = (value) =>
  String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');

const stripTags = (html) => String(html).replace(/<[^>]*>/g, '');

/** JSON that is safe inside a <script type="application/json"> element. */
const scriptJson = (value) => JSON.stringify(value).replace(/</g, '\\u003c').replace(/\u2028/g, '\\u2028').replace(/\u2029/g, '\\u2029');

/** The day after an ISO date (2027-01-01 -> 2027-01-02). */
const nextDay = (date) => new Date(Date.parse(`${date}T00:00:00Z`) + 86400000).toISOString().slice(0, 10);

/**
 * When the launch price ends for new subscriptions: the end of its last day
 * anywhere on Earth (UTC-12), 2027-01-01 -> 2027-01-02T12:00:00Z, as Avo Hub's
 * server counts it.
 */
export const launchEndsAt = (lastDay) => `${nextDay(lastDay)}T12:00:00Z`;

/**
 * A line of a policy's text as HTML: `[label](href)` becomes a link and a
 * bare email address a mailto link; everything else is escaped text.
 */
export function inlineHtml(text) {
  const pattern = /\[([^\]]+)\]\(([^)\s]+)\)|([\w.+-]+@[\w-]+(?:\.[\w-]+)+)/g;
  let html = '';
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    html += escapeHtml(text.slice(last, match.index));
    const [whole, label, href, email] = match;
    if (email) html += `<a href="mailto:${escapeHtml(email)}">${escapeHtml(email)}</a>`;
    else html += `<a href="${escapeHtml(href)}"${/^https?:/.test(href) ? ' rel="noopener"' : ''}>${escapeHtml(label)}</a>`;
    last = match.index + whole.length;
  }
  return html + escapeHtml(text.slice(last));
}

/** A policy in one language: the same shape in both (checked at build). */
function checkLegal(name, doc) {
  const shape = (policy) => policy.sections.map((section) => section.body.map((block) => (Array.isArray(block) ? block.length : 's')).join(','));
  for (const lang of LANGS) {
    const policy = doc[lang];
    if (!policy || typeof policy.title !== 'string' || typeof policy.lead !== 'string' || !Array.isArray(policy.sections) || !policy.sections.length) {
      throw new Error(`src/${name}.json: ${lang} needs a title, a lead and sections`);
    }
  }
  const [first, ...rest] = LANGS;
  for (const lang of rest) {
    if (shape(doc[lang]).join('|') !== shape(doc[first]).join('|')) throw new Error(`src/${name}.json: ${lang} differs in shape from ${first} (sections, paragraphs, lists)`);
  }
}

/** A command as HTML. A line may end between its words, never inside one: `--stay-awake` would read as two dashes apart. */
const commandHtml = (command) =>
  `<code>${command
    .split(' ')
    .map((word) => `<span>${escapeHtml(word)}</span>`)
    .join(' ')}</code>`;

/** A guide's line as HTML: `code` between backticks, then links and addresses as in a policy. */
export const guideHtml = (text) =>
  text
    .split(/(`[^`]+`)/)
    .map((part) => (/^`[^`]+`$/.test(part) ? commandHtml(part.slice(1, -1)) : inlineHtml(part)))
    .join('');

/**
 * A guide (src/guides/<name>.json): { published, updated, picture, en, id }, each language { name, blurb, title,
 * description, heading, lead, pictureAlt, sections: [{ heading, body: [block] }], questions: [{ q, a }] }. A block is a paragraph,
 * a list ([item]), { steps }, { figures: [{ figure, label, text }] }, { table: { caption, head, rows } },
 * { picture, alt, caption } or { note }. Both languages have the same shape.
 */
function checkGuide(name, doc) {
  const fail = (what) => {
    throw new Error(`src/guides/${name}.json: ${what}`);
  };
  for (const date of ['published', 'updated']) if (!/^\d{4}-\d{2}-\d{2}$/.test(doc[date] || '')) fail(`${date} must be a date like 2027-01-02`);
  if (doc.updated < doc.published) fail('updated is before published');
  if (!PICTURES[doc.picture]) fail(`unknown picture "${doc.picture}"`);
  const shape = (block, where) => {
    if (typeof block === 'string') return 'p';
    if (Array.isArray(block)) return `list ${block.length}`;
    const kinds = ['steps', 'figures', 'table', 'picture', 'note'].filter((kind) => kind in block);
    if (kinds.length !== 1) fail(`${where}: a block is one of steps, figures, table, picture and note`);
    const [kind] = kinds;
    if (kind === 'steps' || kind === 'figures') return `${kind} ${block[kind].length}`;
    if (kind === 'table') {
      const { caption, head, rows } = block.table;
      if (!caption || !rows.length || rows.some((row) => row.length !== head.length)) fail(`${where}: a table needs a caption, and every row as many cells as its head`);
      return `table ${rows.length}x${head.length}`;
    }
    if (kind === 'picture') {
      if (!PICTURES[block.picture]) fail(`${where}: unknown picture "${block.picture}"`);
      if (!block.alt || !block.caption) fail(`${where}: a picture needs its alt and caption`);
      return `picture ${block.picture}`;
    }
    return kind;
  };
  const shapes = LANGS.map((lang) => {
    const text = doc[lang];
    for (const key of ['name', 'blurb', 'title', 'description', 'heading', 'lead', 'pictureAlt']) if (typeof text?.[key] !== 'string' || !text[key]) fail(`${lang} needs ${key}`);
    return [
      ...text.sections.map((section, i) => `${section.heading ? 'h' : fail(`${lang}: section ${i + 1} needs a heading`)}:${section.body.map((block, n) => shape(block, `${lang}, section ${i + 1}, block ${n + 1}`)).join(',')}`),
      `questions ${text.questions.length}`,
    ].join('|');
  });
  if (new Set(shapes).size !== 1) fail(`the languages differ in shape\n  ${shapes.join('\n  ')}`);
}

const hash = (text) => createHash('sha256').update(text).digest('hex').slice(0, 10);

function flatten(object, prefix = '', out = {}) {
  for (const [key, value] of Object.entries(object)) {
    const name = prefix ? `${prefix}.${key}` : key;
    if (value && typeof value === 'object' && !Array.isArray(value)) flatten(value, name, out);
    else out[name] = value;
  }
  return out;
}

function lookup(dict, key, lang) {
  const value = key.split('.').reduce((node, part) => (node && typeof node === 'object' ? node[part] : undefined), dict);
  if (typeof value !== 'string') throw new Error(`missing text "${key}" for ${lang}`);
  return value;
}

function lookupOptional(dict, key) {
  return key.split('.').reduce((node, part) => (node && typeof node === 'object' ? node[part] : undefined), dict);
}

function findPlaceholders(value, where = 'config', out = []) {
  if (typeof value === 'string') {
    if (PLACEHOLDER.test(value)) out.push(`${where}: ${value}`);
  } else if (Array.isArray(value)) value.forEach((v, i) => findPlaceholders(v, `${where}[${i}]`, out));
  else if (value && typeof value === 'object') for (const [k, v] of Object.entries(value)) findPlaceholders(v, `${where}.${k}`, out);
  return out;
}

function mergeDeep(base, extra) {
  const out = structuredClone(base);
  for (const [key, value] of Object.entries(extra || {})) {
    if (value && typeof value === 'object' && !Array.isArray(value) && out[key] && typeof out[key] === 'object') out[key] = mergeDeep(out[key], value);
    else out[key] = value;
  }
  return out;
}

export async function loadConfig(overrides = {}) {
  const file = pathToFileURL(path.join(ROOT, 'site.config.mjs')).href;
  const { default: config } = await import(`${file}?v=${Date.now()}`);
  return mergeDeep(config, overrides);
}

function checkConfig(config) {
  const errors = [];
  const url = (value, name, { optional = false } = {}) => {
    if (value === null || value === undefined || value === '') {
      if (!optional) errors.push(`${name} is required`);
      return;
    }
    try {
      const u = new URL(value);
      if (!['https:', 'http:', 'mailto:'].includes(u.protocol)) errors.push(`${name} must be an http(s) URL`);
    } catch {
      errors.push(`${name} is not a valid URL: ${value}`);
    }
  };
  url(config.siteUrl, 'siteUrl');
  url(config.githubUrl, 'githubUrl');
  url(config.release?.downloadUrl, 'release.downloadUrl', { optional: true });
  url(config.hub?.githubUrl, 'hub.githubUrl');
  url(config.hub?.release?.downloadUrl, 'hub.release.downloadUrl', { optional: true });
  url(config.hub?.accountUrl, 'hub.accountUrl');
  try {
    if (new URL(config.hub?.accountUrl).pathname !== '/') errors.push('hub.accountUrl must be the account\'s address itself, ending in /');
  } catch {}
  const legal = config.hub?.legal;
  if (!legal?.seller) errors.push('hub.legal.seller is required');
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(legal?.email || '')) errors.push('hub.legal.email is not an email address');
  if (!/^\d{4}-\d{2}-\d{2}$/.test(legal?.updated || '')) errors.push('hub.legal.updated must be a date like 2026-10-31');
  for (const [name, value] of Object.entries(legal?.plan || {})) {
    if (!(typeof value === 'string' ? value : Number.isFinite(value) && value > 0)) errors.push(`hub.legal.plan.${name} is not valid`);
  }
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(config.contact?.email || '')) errors.push('contact.email is not an email address');
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(config.legal?.email || '')) errors.push('legal.email is not an email address');
  if (!/^\d{4}-\d{2}-\d{2}$/.test(config.legal?.updated || '')) errors.push('legal.updated must be a date like 2026-11-01');
  const pricing = config.hub?.pricing;
  if (!/^\d{4}-\d{2}-\d{2}$/.test(pricing?.launchEnds || '')) errors.push('hub.pricing.launchEnds must be a date like 2027-01-01');
  for (const tier of ['launch', 'standard']) {
    for (const period of ['month', 'year']) {
      const pair = pricing?.[tier]?.[period];
      if (!Array.isArray(pair) || pair.length !== 2 || !pair.every((n) => Number.isFinite(n) && n > 0)) errors.push(`hub.pricing.${tier}.${period} must be [first device, each one after], in US dollars`);
    }
  }
  try {
    fontSetName(config.fonts);
  } catch (error) {
    errors.push(error.message.replace('site.config.mjs: ', ''));
  }
  const channels = config.support?.channels;
  if (!Array.isArray(channels)) errors.push('support.channels must be a list');
  else {
    channels.forEach((c, i) => {
      if (!c.name) errors.push(`support.channels[${i}].name is required`);
      if (!c.url && !c.details) errors.push(`support.channels[${i}] needs a url or details`);
      url(c.url, `support.channels[${i}].url`, { optional: true });
      if (c.frequency && !['monthly', 'once', 'monthly-or-once'].includes(c.frequency)) errors.push(`support.channels[${i}].frequency is not valid`);
    });
  }
  if (errors.length) throw new Error(`site.config.mjs:\n  - ${errors.join('\n  - ')}`);
}

async function checkDictionaries(dicts) {
  const keys = Object.fromEntries(LANGS.map((lang) => [lang, Object.keys(flatten(dicts[lang])).sort()]));
  const [first, ...rest] = LANGS;
  for (const lang of rest) {
    const missing = keys[first].filter((k) => !keys[lang].includes(k));
    const extra = keys[lang].filter((k) => !keys[first].includes(k));
    if (missing.length || extra.length) {
      throw new Error(`src/i18n/${lang}.json differs from ${first}.json\n  missing: ${missing.join(', ') || '-'}\n  extra: ${extra.join(', ') || '-'}`);
    }
  }
}

// ------------------------------------------------------------------- render

function render(template, ctx, depth = 0) {
  if (depth > 6) throw new Error('partials nest too deeply');
  template = template.replace(/\{\{\s*p:([^}]+)\}\}/g, (match, args) => ctx.picture(...args.split('|').map((a) => a.trim())));
  return template.replace(/\{\{\s*(>|[tavh]:)\s*([\w.-]+)\s*\}\}/g, (match, kind, key) => {
    switch (kind) {
      case '>': {
        const partial = ctx.partials[key];
        if (partial === undefined) throw new Error(`unknown partial "${key}"`);
        return render(partial, ctx, depth + 1);
      }
      case 't:':
        return ctx.text(key);
      case 'a:':
        return escapeHtml(stripTags(ctx.text(key)));
      case 'v:':
        if (!(key in ctx.vars)) throw new Error(`unknown variable "${key}" in ${ctx.page}`);
        return escapeHtml(ctx.vars[key]);
      case 'h:':
        if (!(key in ctx.html)) throw new Error(`unknown block "${key}" in ${ctx.page}`);
        return ctx.html[key];
      default:
        return match;
    }
  });
}

function relativeRoot(outPath) {
  const depth = outPath.split('/').length - 1;
  return '../'.repeat(depth);
}

function channelList(channels, t) {
  const frequency = { monthly: t('support.monthly'), once: t('support.once'), 'monthly-or-once': t('support.monthlyOrOnce') };
  const items = channels.map((c) => {
    const meta = [frequency[c.frequency], c.currency].filter(Boolean).join(' · ');
    const inner = [
      `<span class="channel-name">${escapeHtml(c.name)}</span>`,
      meta ? `<span class="channel-meta">${escapeHtml(meta)}</span>` : '',
      c.url ? `<svg class="icon" aria-hidden="true" focusable="false"><use href="#i-arrow"/></svg>` : '',
      c.details ? `<span class="channel-details">${escapeHtml(c.details)}</span>` : '',
    ].join('');
    return c.url
      ? `<li><a class="channel" href="${escapeHtml(c.url)}" rel="noopener">${inner}</a></li>`
      : `<li><div class="channel">${inner}</div></li>`;
  });
  return `<ul class="channels">\n${items.join('\n')}\n</ul>`;
}

// A plain summary of both apps for language models and other readers
// (llmstxt.org), in English, from the same facts as the pages.
function llmsText({ config, siteUrl, githubUrl, dict, guides }) {
  const say = (key) => stripTags(lookup(dict, key, 'en')).replace(/&amp;/g, '&');
  const p = config.hub.pricing;
  const ends = new Intl.DateTimeFormat('en-US', { dateStyle: 'long', timeZone: 'UTC' }).format(new Date(`${p.launchEnds}T00:00:00Z`));
  const release = config.release || {};
  const guideLines = (app) => GUIDES.filter((page) => page.guide === app).map((page) => `- Guide: [${guides[page.text].en.name}](${siteUrl}/${page.paths.en}): ${guides[page.text].en.description}`);
  return [
    '# Avo',
    '',
    `> ${say('meta.slogan')} Avo is a free, open-source Android emulator for Macs with Apple silicon: it runs Android apps and games on the Mac, each in its own window. Avo Hub, its sibling app, mirrors an Android phone of any brand to the Mac and controls it, with its notifications, messages, calls and files.`,
    '',
    '## Avo: Android apps and games on the Mac',
    '',
    `- [Avo](${siteUrl}/): ${say('meta.homeDescription')}`,
    `- [Avo in Indonesian](${siteUrl}/id/)`,
    `- Requirements: a Mac with Apple silicon (M1, M2, M3, M4, M5 or newer), macOS 15 Sequoia or newer, 10 GB of free space. Intel Macs are not supported.`,
    `- Price: free, with no ads and no account. Open source under the Apache License 2.0.`,
    '- Features:',
    ...say('meta.avoFeatureList').split('; ').map((feature) => `  - ${feature}`),
    ...(release.available ? [`- Download: [Avo ${release.version}](${release.downloadUrl}) (disk image)`] : []),
    `- [Source code and documentation](${githubUrl})`,
    ...guideLines('avo'),
    `- [Terms of Use](${siteUrl}/terms/), [Privacy Policy](${siteUrl}/privacy/), in Indonesian under ${siteUrl}/id/: no account, no analytics or tracking; what Avo keeps stays on the Mac.`,
    '',
    '## Avo Hub: your Android phone on your Mac',
    '',
    `- [Avo Hub](${siteUrl}/hub/): ${say('meta.hubDescription')}`,
    `- [Avo Hub in Indonesian](${siteUrl}/id/hub/)`,
    `- Requirements: a Mac with Apple silicon (M1 or newer) on macOS 15 Sequoia or newer; an Android phone or tablet of any brand on Android 11 or newer.`,
    '- Features:',
    ...say('meta.hubFeatureList').split('; ').map((feature) => `  - ${feature}`),
    `- Status: ${config.hub.release?.available ? `version ${config.hub.release.version} is out` : 'in development; no build is published yet'}.`,
    `- Price: free over a USB cable and the same Wi-Fi, with or without an account. Pro, for internet use without a monthly allowance and extras: launch price until ${ends}, $${p.launch.month[0]} a month for the first device and $${p.launch.month[1]} for each one after, or $${p.launch.year[0]} and $${p.launch.year[1]} a year; after that $${p.standard.month[0]} and $${p.standard.month[1]} a month, or $${p.standard.year[0]} and $${p.standard.year[1]} a year. Launch subscribers keep their price while they stay subscribed.`,
    `- [Pricing](${siteUrl}/hub/pricing/), [Terms](${siteUrl}/hub/terms/), [Privacy](${siteUrl}/hub/privacy/), [Refunds](${siteUrl}/hub/refunds/), in Indonesian under ${siteUrl}/id/hub/`,
    `- Pro is sold by ${config.hub.legal.seller}; payments go through PayPal. Sign in and subscribe at ${config.hub.accountUrl}`,
    ...guideLines('hub'),
    '',
    '## Contact',
    '',
    `- ${config.contact.email}`,
    '',
  ].join('\n');
}

// -------------------------------------------------------------------- build

// Avo Hub's update feed (src/hub/appcast.xml, made by its scripts/build-dmg.sh), published as /hub/appcast.xml: installed
// copies read it once a day, so it must name the very disk image the page offers, signed.
export function checkHubFeed(feed, downloadUrl) {
  const enclosures = [...feed.matchAll(/<enclosure\b[^>]*>/g)].map(([tag]) => tag);
  if (!enclosures.length) return 'src/hub/appcast.xml names no download';
  const newest = enclosures[0];
  if (newest.match(/\burl="([^"]*)"/)?.[1] !== downloadUrl) return 'src/hub/appcast.xml and hub.release.downloadUrl name different disk images';
  if (!/\bsparkle:edSignature="[^"]+"/.test(newest)) return 'src/hub/appcast.xml carries no signature: installed copies would refuse the update';
  return null;
}

export async function build({ hubFeed, outDir = path.join(ROOT, 'dist'), strict = false, overrides = {}, quiet = false, now = new Date() } = {}) {
  const log = quiet ? () => {} : (...args) => console.log(...args);
  const config = await loadConfig(overrides);
  checkConfig(config);
  const placeholders = findPlaceholders(config);
  if (strict && placeholders.length) {
    throw new Error(`site.config.mjs still has placeholders:\n  - ${placeholders.join('\n  - ')}`);
  }

  // `hubFeed`: a feed of the test's own, or null for none.
  const updateFeed = hubFeed === undefined ? await readFile(path.join(ROOT, 'src/hub/appcast.xml'), 'utf8').catch(() => null) : hubFeed;
  const feedProblem = updateFeed && checkHubFeed(updateFeed, config.hub.release?.downloadUrl);
  if (feedProblem) throw new Error(feedProblem);

  const dicts = {};
  for (const lang of LANGS) dicts[lang] = JSON.parse(await readFile(path.join(ROOT, 'src/i18n', `${lang}.json`), 'utf8'));
  await checkDictionaries(dicts);

  const legalDocs = {};
  for (const name of LEGAL) {
    legalDocs[name] = JSON.parse(await readFile(path.join(ROOT, 'src', `${name}.json`), 'utf8'));
    checkLegal(name, legalDocs[name]);
  }

  const guides = {};
  for (const { text } of GUIDES) {
    // {version}, {size} and {hubVersion} follow the releases, in titles and descriptions too.
    const source = await readFile(path.join(ROOT, 'src/guides', `${text}.json`), 'utf8');
    guides[text] = JSON.parse(source.replace(/\{(version|size|hubVersion)\}/g, (_, name) => ({ version: config.release.version, size: config.release.size, hubVersion: config.hub.release.version })[name] || ''));
    checkGuide(text, guides[text]);
  }

  const partials = {};
  for (const file of await readdir(path.join(ROOT, 'src/partials'))) {
    if (file.endsWith('.html')) partials[file.slice(0, -5)] = await readFile(path.join(ROOT, 'src/partials', file), 'utf8');
  }

  // Everything is written to a staging folder and swapped in at the end, so a
  // failed build (say, a typo while editing) never leaves a broken site behind.
  const finalDir = outDir;
  outDir = `${finalDir}.building-${process.pid}`;
  await rm(outDir, { recursive: true, force: true });
  await mkdir(outDir, { recursive: true });
  // Assets, without the typeface library: only the chosen set is published.
  const fontSet = FONT_SETS[fontSetName(config.fonts)];
  const fontsDir = path.join(ROOT, 'src/assets/fonts');
  const fontCssDir = path.join(ROOT, 'src/assets/css/fonts');
  await cp(path.join(ROOT, 'src/assets'), path.join(outDir, 'assets'), {
    recursive: true,
    filter: (source) => !source.startsWith(fontsDir) && !source.startsWith(fontCssDir),
  });
  for (const family of fontSet.families) {
    await cp(path.join(fontsDir, family), path.join(outDir, 'assets/fonts', family), { recursive: true });
  }
  const fontCss = await readFile(path.join(fontCssDir, `${fontSetName(config.fonts)}.css`), 'utf8');
  const siteCssPath = path.join(outDir, 'assets/css/site.css');
  await writeFile(siteCssPath, `${await readFile(siteCssPath, 'utf8')}\n/* ------------------------------------------- Typeface set ${fontSet.letter} */\n\n${fontCss}`);

  const css = await readFile(path.join(outDir, 'assets/css/site.css'), 'utf8');
  const jsFiles = (await readdir(path.join(outDir, 'assets/js'))).sort();
  const js = (await Promise.all(jsFiles.map((f) => readFile(path.join(outDir, 'assets/js', f), 'utf8')))).join('\n');
  const cssVersion = hash(css);
  const jsVersion = hash(js);

  const siteUrl = config.siteUrl.replace(/\/+$/, '');
  const basePath = new URL(`${siteUrl}/`).pathname;
  const githubUrl = config.githubUrl.replace(/\/+$/, '');
  const blobUrl = `${githubUrl}/blob/${config.githubBranch || 'main'}`;
  const hubGithubUrl = config.hub.githubUrl.replace(/\/+$/, '');
  const hubRelease = config.hub.release || {};
  // A private repository is empty to visitors: no links to it, no open-source claim.
  const hubOpen = Boolean(config.hub.openSource);
  const csp = [
    "default-src 'self'",
    "script-src 'self'",
    "style-src 'self'",
    "img-src 'self' data:",
    "font-src 'self'",
    "connect-src 'self'",
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'none'",
    "frame-src 'none'",
    "manifest-src 'self'",
  ].join('; ');
  const year = String(new Date().getUTCFullYear());
  const written = [];
  const imageEntries = {}; // page id -> [{ loc, title }] for the sitemap
  const release = config.release || {};
  const downloadUrl = release.downloadUrl || `${githubUrl}/releases/latest`;
  const hubDownloadUrl = hubRelease.downloadUrl || `${hubGithubUrl}/releases/latest`;
  // The Avo Hub account, and Pro's prices now: the launch ones until their end, by the build's clock
  // (the pricing page's script then follows the visitor's).
  const accountUrl = config.hub.accountUrl;
  const legal = config.hub.legal;
  const launchEnd = launchEndsAt(config.hub.pricing.launchEnds);
  const currentList = now.getTime() < Date.parse(launchEnd) ? 'launch' : 'standard';
  const icon = (name) => `<svg class="icon" aria-hidden="true" focusable="false"><use href="#i-${name}"/></svg>`;
  const shotUrl = (name) => `${siteUrl}/assets/img/screens/${name}-${PICTURES[name].widths.at(-1)}.jpg`;

  for (const page of PAGES) {
    const template = await readFile(path.join(ROOT, 'src/pages', page.template), 'utf8');
    for (const lang of Object.keys(page.paths)) {
      const other = lang === 'en' ? 'id' : 'en';
      const outPath = page.paths[lang] ? (page.paths[lang].endsWith('/') ? `${page.paths[lang]}index.html` : page.paths[lang]) : 'index.html';
      const is404 = page.id === '404';
      // GitHub Pages serves 404.html at any depth, so it links from the site root.
      const root = is404 ? basePath : relativeRoot(outPath);
      const dict = dicts[lang];
      const homePath = lang === 'en' ? '' : 'id/';
      const hubPath = lang === 'en' ? 'hub/' : 'id/hub/';
      const hrefTo = (target) => `${root}${target}` || './';
      // Avo Hub's plans and policies, in the page's language: this site's pages.
      const hubPagePath = (name) => `${hubPath}${name}/`;
      const hubLinks = Object.fromEntries(
        HUB_PAGES.map((name) => [name, page.hub === name ? './' : page.hub ? `../${name}/` : hrefTo(hubPagePath(name))]),
      );
      // Avo's own policies, in the page's language: /terms/ and /privacy/ (or /id/...).
      const avoPagePath = (name) => `${homePath}${name}/`;
      const avoLinks = Object.fromEntries(
        AVO_PAGES.map((name) => [name, page.avo === name ? './' : page.avo ? `../${name}/` : hrefTo(avoPagePath(name))]),
      );
      // The guides, in the page's language: {lightGuide} and the like in any text.
      const guideLinks = Object.fromEntries(GUIDES.map((guide) => [guide.token, hrefTo(guide.paths[lang] ?? guide.paths.en)]));
      // Pro's prices and the launch price's last day, as the page writes them.
      const prices = config.hub.pricing;
      const priceTokens = Object.fromEntries(
        ['launch', 'standard'].flatMap((tier) =>
          ['month', 'year'].flatMap((period) => {
            const Period = period === 'month' ? 'Month' : 'Year';
            return [[`${tier}First${Period}`, `$${prices[tier][period][0]}`], [`${tier}Extra${Period}`, `$${prices[tier][period][1]}`]];
          }),
        ),
      );
      const launchEnds = new Intl.DateTimeFormat(lang === 'en' ? 'en-US' : 'id-ID', { dateStyle: 'long', timeZone: 'UTC' }).format(new Date(`${prices.launchEnds}T00:00:00Z`)).replace(/ /g, '\u00a0');
      const longDate = (iso) => new Intl.DateTimeFormat(lang === 'en' ? 'en-US' : 'id-ID', { dateStyle: 'long', timeZone: 'UTC' }).format(new Date(`${iso}T00:00:00Z`));
      const tokens = {
        github: githubUrl,
        blob: blobUrl,
        contactEmail: config.contact.email,
        hubGithub: hubGithubUrl,
        hubPricing: hubLinks.pricing,
        hubTerms: hubLinks.terms,
        hubPrivacy: hubLinks.privacy,
        hubRefunds: hubLinks.refunds,
        avoTerms: avoLinks.terms,
        avoPrivacy: avoLinks.privacy,
        ...guideLinks,
        size: config.release?.size || '',
        account: accountUrl,
        seller: legal.seller,
        hubEmail: legal.email,
        launchEnds,
        ...Object.fromEntries(Object.entries(legal.plan).map(([name, value]) => [name, String(value)])),
        ...priceTokens,
      };
      const text = (key, extra = {}) => lookup(dict, key, lang).replace(/\{(\w+)\}/g, (m, name) => (name in extra ? extra[name] : name in tokens ? escapeHtml(tokens[name]) : m));
      const t = (key, extra) => text(key, extra);
      const counterpart = page.paths[other] ?? null;
      const canonical = `${siteUrl}/${page.paths[lang]}`;
      const homeUrl = `${siteUrl}/${homePath}`;
      const hubUrl = `${siteUrl}/${hubPath}`;
      const pictures = [];

      const pictureOf = (name, altText, sizesKey, ...flags) => {
        const info = PICTURES[name];
        if (!info) throw new Error(`unknown picture "${name}" in ${page.template}`);
        const sizes = SIZES[sizesKey];
        if (!sizes) throw new Error(`unknown sizes "${sizesKey}" in ${page.template}`);
        const decor = flags.includes('decor');
        const eager = flags.includes('eager');
        const alt = decor ? '' : escapeHtml(altText);
        const set = (ext) => info.widths.map((w) => `${root}assets/img/screens/${name}-${w}.${ext} ${w}w`).join(', ');
        const largest = info.widths.at(-1);
        if (!decor) pictures.push({ loc: shotUrl(name), title: altText });
        const loading = eager ? 'fetchpriority="high"' : 'loading="lazy" decoding="async"';
        return [
          '<picture>',
          `<source type="image/avif" srcset="${escapeHtml(set('avif'))}" sizes="${escapeHtml(sizes)}">`,
          `<source type="image/webp" srcset="${escapeHtml(set('webp'))}" sizes="${escapeHtml(sizes)}">`,
          `<img src="${escapeHtml(`${root}assets/img/screens/${name}-${largest}.jpg`)}" srcset="${escapeHtml(set('jpg'))}" sizes="${escapeHtml(sizes)}" width="${info.width}" height="${info.height}" alt="${alt}" ${loading}>`,
          '</picture>',
        ].join('');
      };
      const picture = (name, altKey, sizesKey, ...flags) => pictureOf(name, flags.includes('decor') ? '' : stripTags(t(altKey)), sizesKey, ...flags);
      // The first screen's picture, fetched before the stylesheet asks for it.
      const guideDoc = page.guide ? guides[page.text] : null;
      const guide = guideDoc?.[lang];
      const heroPicture = { home: 'library', hub: 'hub-overview' }[page.id] ?? guideDoc?.picture;
      const heroPreload = heroPicture
        ? `<link rel="preload" as="image" type="image/avif" imagesrcset="${escapeHtml(PICTURES[heroPicture].widths.map((w) => `${root}assets/img/screens/${heroPicture}-${w}.avif ${w}w`).join(', '))}" imagesizes="${escapeHtml(guide ? SIZES.guide : SIZES.hero)}" fetchpriority="high">`
        : '';

      const pageHome = page.id === 'home' ? '' : hrefTo(homePath);
      const pageHub = page.id === 'hub' ? '' : hrefTo(hubPath);
      const navItems = page.id === 'hub'
        ? [
            [`#features`, t('nav.hubFeatures')],
            [`#how`, t('nav.hubHow')],
            [`#faq`, t('nav.hubFaq')],
            [hrefTo(hubPath), t('nav.hub'), 'page'],
          ]
        : page.hub || page.guide === 'hub'
          ? [
              [`${hrefTo(hubPath)}#features`, t('nav.hubFeatures')],
              [`${hrefTo(hubPath)}#how`, t('nav.hubHow')],
              [`${hrefTo(hubPath)}#faq`, t('nav.hubFaq')],
              [hrefTo(hubPath), t('nav.hub')],
            ]
          : [
            [`${pageHome}#mac`, t('nav.mac')],
            [`${pageHome}#gaming`, t('nav.gaming')],
            [`${pageHome}#how`, t('nav.how')],
            [`${pageHome}#faq`, t('nav.faq')],
            [hrefTo(hubPath), t('nav.hub')],
          ];

      // ------------------------------------------------ Avo: release switches
      const releaseLine = release.available
        ? escapeHtml(stripTags(t('release.statusReleased', { version: release.version || '', size: release.size ? ` · ${release.size}` : '' })))
        : t('release.statusUnreleased');
      const releaseFacts = release.available
        ? `        <li class="fact-strong">${releaseLine}</li>\n        <li>${t('release.downloadMeta')}</li>`
        : `        <li class="fact-strong" title="${escapeHtml(stripTags(t('release.unreleasedNote')))}">${releaseLine}</li>`;
      const heroCtas = release.available
        ? [
            '<p class="cta-row">',
            `<a class="btn btn-primary" href="${escapeHtml(downloadUrl)}">${icon('down')}${t('release.download')}</a>`,
            `<a class="text-link" href="${escapeHtml(hrefTo(hubPath))}">${t('hero.hubLink')}${icon('arrow')}</a>`,
            '</p>',
          ].join('\n')
        : [
            '<p class="cta-row">',
            `<a class="btn btn-primary" href="${escapeHtml(githubUrl)}">${t('release.watch')}${icon('arrow')}</a>`,
            `<a class="text-link" href="${escapeHtml(githubUrl)}#building">${t('release.build')}</a>`,
            '</p>',
          ].join('\n');
      const ctaButtons = release.available
        ? `<p class="cta-row"><a class="btn btn-ink" href="${escapeHtml(downloadUrl)}">${icon('down')}${t('release.download')}</a><span class="cta-meta">${releaseLine}</span></p>`
        : `<p class="cta-row"><a class="btn btn-ink" href="${escapeHtml(githubUrl)}">${t('release.watch')}${icon('arrow')}</a></p>`;
      const sizeFigure = release.available && release.size
        ? `        <div class="figure-item"><dt><span class="figure">${escapeHtml(release.size)}</span><span class="figure-label">${t('req.sizeLabel')}</span></dt><dd>${t('req.sizeText')}</dd></div>`
        : '';
      const headerAction = page.id === 'hub-pricing'
        ? `      <a class="btn btn-primary btn-small header-action" href="${escapeHtml(`${accountUrl}?pro=month`)}">${t('hubPricing.proCta')}</a>`
        : page.guide === 'hub' && hubRelease.available
        ? `      <a class="btn btn-primary btn-small header-action" href="${escapeHtml(hubDownloadUrl)}">${icon('down')}${t('common.download')}</a>`
        : page.id === 'hub' || page.hub || page.guide === 'hub'
        ? `      <a class="btn btn-primary btn-small header-action" href="${escapeHtml(hubLinks.pricing)}">${t('common.pricing')}</a>`
        : release.available
          ? `      <a class="btn btn-primary btn-small header-action" href="${escapeHtml(downloadUrl)}">${icon('down')}${t('common.download')}</a>`
          : `      <a class="btn btn-primary btn-small header-action" href="${escapeHtml(githubUrl)}">${t('common.github')}</a>`;

      // -------------------------------------------- Avo Hub: release switches
      const hubStatus = hubRelease.available
        ? `<strong>${escapeHtml(stripTags(t('hub.statusReleased', { version: escapeHtml(hubRelease.version || '') })))}</strong>`
        : `<strong title="${escapeHtml(stripTags(t(hubOpen ? 'hub.unreleasedNote' : 'hub.unreleasedNotePrivate')))}">${t('hub.statusUnreleased')}</strong>`;
      const hubCtas = hubRelease.available
        ? [
            '<p class="cta-row">',
            `<a class="btn btn-primary" href="${escapeHtml(hubDownloadUrl)}">${icon('down')}${t('hub.download')}</a>`,
            `<a class="text-link" href="${escapeHtml(hubLinks.pricing)}">${t('hub.pricingCta')}${icon('arrow')}</a>`,
            '</p>',
            `<p class="cta-meta">${t('hub.downloadMeta')}</p>`,
          ].join('\n')
        : [
            '<p class="cta-row">',
            `<a class="btn btn-primary" href="${escapeHtml(hubLinks.pricing)}">${t('hub.pricingCta')}${icon('arrow')}</a>`,
            `<a class="text-link" href="#how">${t('hub.howLink')}${icon('down')}</a>`,
            '</p>',
          ].join('\n');
      const hubGetCtas = hubRelease.available
        ? `<p class="cta-row"><a class="btn btn-ink" href="${escapeHtml(hubDownloadUrl)}">${icon('down')}${t('hub.download')}</a><span class="cta-meta">${t('hub.downloadMeta')}</span></p>`
        : [
            '<p class="cta-row">',
            `<a class="btn btn-ink" href="${escapeHtml(hubLinks.pricing)}">${t('hub.pricingCta')}${icon('arrow')}</a>`,
            `<a class="btn btn-quiet-ink" href="${escapeHtml(hrefTo(homePath))}">${t('hub.get.avoCta')}${icon('arrow')}</a>`,
            ...(hubOpen ? [`<a class="text-link" href="${escapeHtml(hubGithubUrl)}">${t('hub.watch')}${icon('arrow')}</a>`] : []),
            '</p>',
          ].join('\n');

      // ------------------------------------- Avo Hub's pricing and policies
      const pricingUrl = `${siteUrl}/${hubPagePath('pricing')}`;
      const hubTabs = [
        `<nav class="hub-tabs" aria-label="${escapeHtml(stripTags(t('hubLegal.nav')))}">`,
        '  <ul>',
        ...HUB_PAGES.map((name) => `    <li><a href="${escapeHtml(hubLinks[name])}"${page.hub === name ? ' aria-current="page"' : ''} data-hub-tab="${name}">${t(`hubLegal.${name}`)}</a></li>`),
        '  </ul>',
        '</nav>',
      ].join('\n');
      // Avo's two policies side by side, apart from Avo Hub's four.
      const avoTabs = [
        `<nav class="legal-tabs" aria-label="${escapeHtml(stripTags(t('avoLegal.nav')))}">`,
        '  <ul>',
        ...AVO_PAGES.map((name) => `    <li><a href="${escapeHtml(avoLinks[name])}"${page.avo === name ? ' aria-current="page"' : ''} data-avo-tab="${name}">${t(`avoLegal.${name}`)}</a></li>`),
        '  </ul>',
        '</nav>',
      ].join('\n');
      // Pro's prices on one list, as the pricing page's wording names them.
      const listValues = (list) => {
        const { month, year } = prices[list];
        return { firstMonth: `$${month[0]}`, extraMonth: `$${month[1]}`, firstYear: `$${year[0]}`, extraYear: `$${year[1]}` };
      };
      // What differs between the launch and the standard prices: both, the
      // list not in force hidden (site.js follows the visitor's clock).
      const shown = (list) => (list === currentList ? '' : ' hidden');
      const byList = (render) => {
        const [launch, standard] = ['launch', 'standard'].map(render);
        if (launch === standard) return launch;
        return `<span data-price-list="launch"${shown('launch')}>${launch}</span><span data-price-list="standard"${shown('standard')}>${standard}</span>`;
      };
      // Each price as both lists' figures, for the wording to place.
      const pricesNow = Object.fromEntries(['firstMonth', 'extraMonth', 'firstYear', 'extraYear'].map((name) => [name, byList((list) => listValues(list)[name])]));
      const total = (list, period, devices) => prices[list][period][0] + (devices - 1) * prices[list][period][1];
      const pricingRows = [1, 2, 3, 5]
        .map((devices) => {
          const name = devices === 1 ? t('hubPricing.exampleOne') : t('hubPricing.exampleOther', { count: String(devices) });
          const cell = (period) => `<td>${byList((list) => `$${total(list, period, devices)}`)}</td>`;
          return `            <tr><th scope="row">${name}</th>${cell('month')}${cell('year')}</tr>`;
        })
        .join('\n');
      // A policy's text, filled and linked. Avo Hub's: the same placeholders
      // as Avo Hub's account pages; Avo's: its repository, its address and
      // the way to Avo Hub's.
      const legalValues = page.avo
        ? {
            email: config.legal.email,
            github: githubUrl,
            license: `${blobUrl}/LICENSE`,
            notice: `${blobUrl}/NOTICE`,
            issues: `${githubUrl}/issues`,
            security: `${githubUrl}/security/advisories/new`,
            support: `${hrefTo(homePath)}#support`,
            avoTerms: avoLinks.terms,
            avoPrivacy: avoLinks.privacy,
            hubTerms: hubLinks.terms,
            hubPrivacy: hubLinks.privacy,
          }
        : {
            seller: legal.seller,
            email: legal.email,
            launchUntil: longDate(prices.launchEnds),
            account: accountUrl,
            hubPricing: hubLinks.pricing,
            hubTerms: hubLinks.terms,
            hubPrivacy: hubLinks.privacy,
            hubRefunds: hubLinks.refunds,
            ...Object.fromEntries(Object.entries(legal.plan).map(([name, value]) => [name, String(value)])),
          };
      const fillLegal = (line) =>
        line.replace(/\{(\w+)\}/g, (match, name) => {
          if (!(name in legalValues)) throw new Error(`src/${page.legal}.json: unknown placeholder ${match}`);
          return legalValues[name];
        });
      const legalLine = (line) => inlineHtml(fillLegal(line));
      const policy = page.legal ? legalDocs[page.legal][lang] : null;
      const legalSections = policy
        ? policy.sections
            .map((section, index) => {
              const id = `section-${index + 1}`;
              const body = section.body
                .map((block) => (Array.isArray(block) ? `    <ul class="legal-list">\n${block.map((item) => `      <li>${legalLine(item)}</li>`).join('\n')}\n    </ul>` : `    <p>${legalLine(block)}</p>`))
                .join('\n');
              return `  <section class="legal-section" id="${id}" aria-labelledby="${id}-title">\n    <h2 id="${id}-title" class="legal-heading"><span class="legal-number">${index + 1}</span>${legalLine(section.heading)}</h2>\n${body}\n  </section>`;
            })
            .join('\n')
        : '';
      const legalToc = policy
        ? policy.sections.map((section, index) => `          <li><a href="#section-${index + 1}">${legalLine(section.heading)}</a></li>`).join('\n')
        : '';

      // ------------------------------------------------------------- a guide
      const guideTokens = {
        ...tokens,
        avo: hrefTo(homePath),
        hub: hrefTo(hubPath),
        ideas: `${accountUrl}ideas${lang === 'id' ? '?lang=id' : ''}`,
        download: downloadUrl,
        hubDownload: hubDownloadUrl,
        checked: guideDoc ? longDate(guideDoc.updated) : '',
      };
      // A guide's line: the places it names, then links and code, then Pro's prices in force ({proFirstMonth}).
      const proPrice = (match, name) => pricesNow[`${name[0].toLowerCase()}${name.slice(1)}`] ?? match;
      const guideFill = (line) =>
        line.replace(/\{(\w+)\}/g, (match, name) => {
          if (name in guideTokens) return guideTokens[name];
          if (/^pro[A-Z]/.test(name) && proPrice(match, name.slice(3)) !== match) return match;
          throw new Error(`src/guides/${page.text}.json: unknown placeholder ${match}`);
        });
      const guideLine = (line) => guideHtml(guideFill(line)).replace(/\{pro(\w+)\}/g, proPrice);
      const guideCell = (tag, text, scope, own) => `<${tag}${scope ? ` scope="${scope}"` : ''}${own ? ' class="is-own"' : ''}>${guideLine(text)}</${tag}>`;
      const guideBlock = (block, id) => {
        if (typeof block === 'string') return `    <p>${guideLine(block)}</p>`;
        if (Array.isArray(block)) return `    <ul class="plain-list">\n${block.map((item) => `      <li>${guideLine(item)}</li>`).join('\n')}\n    </ul>`;
        if (block.steps) return `    <ol class="guide-steps">\n${block.steps.map((item) => `      <li><p>${guideLine(item)}</p></li>`).join('\n')}\n    </ol>`;
        if (block.note) return `    <p class="guide-note">${guideLine(block.note)}</p>`;
        if (block.figures) {
          return `    <dl class="figures guide-figures">\n${block.figures
            .map((item) => `      <div class="figure-item"><dt><span class="figure">${guideLine(item.figure)}</span><span class="figure-label">${guideLine(item.label)}</span></dt><dd>${guideLine(item.text)}</dd></div>`)
            .join('\n')}\n    </dl>`;
        }
        if (block.picture) {
          return `    <figure class="guide-shot"><div class="window" data-zoom>${pictureOf(block.picture, block.alt, 'guideShot')}</div><figcaption>${guideLine(block.caption)}</figcaption></figure>`;
        }
        const { caption, head, rows } = block.table;
        // Avo's own column, or its own row, stands out.
        const own = (cell) => /^Avo( Hub)?$/.test(stripTags(guideLine(cell)));
        // Wider than a phone: it scrolls sideways on its own, by keyboard too.
        return [
          `    <div class="guide-table" role="region" aria-labelledby="${id}" tabindex="0">`,
          '      <table>',
          `        <caption id="${id}">${guideLine(caption)}</caption>`,
          `        <thead><tr>${head.map((cell) => (cell ? guideCell('th', cell, 'col', own(cell)) : '<td></td>')).join('')}</tr></thead>`,
          '        <tbody>',
          ...rows.map(([first, ...cells]) => `          <tr>${guideCell('th', first, 'row', own(first))}${cells.map((cell, n) => guideCell('td', cell, '', own(first) || own(head[n + 1]))).join('')}</tr>`),
          '        </tbody>',
          '      </table>',
          '    </div>',
        ].join('\n');
      };
      const guideSections = guide
        ? guide.sections
            .map((section, index) => {
              const id = `section-${index + 1}`;
              const body = section.body.map((block, n) => guideBlock(block, `${id}-table-${n + 1}`)).join('\n');
              return `  <section class="guide-section" id="${id}" aria-labelledby="${id}-title">\n    <h2 id="${id}-title" class="h-sub">${guideLine(section.heading)}</h2>\n${body}\n  </section>`;
            })
            .join('\n')
        : '';
      const guideToc = guide
        ? [...guide.sections.map((section, index) => [`#section-${index + 1}`, section.heading]), ['#questions', stripTags(t('guide.questions'))]]
            .map(([href, label]) => `          <li><a href="${href}">${guideLine(label)}</a></li>`)
            .join('\n')
        : '';
      // Each guide by its name: under this page, the others, its own app's first; in the footer, all of them.
      const guideItem = (other) => `<a href="${escapeHtml(guideLinks[other.token])}">${escapeHtml(guides[other.text][lang].name)}</a>`;
      const moreGuides = page.guide
        ? GUIDES.filter((other) => other !== page)
            .sort((a, b) => Number(b.guide === page.guide) - Number(a.guide === page.guide))
            .map((other) => `          <li><p class="guide-more-name">${guideItem(other)}</p><p>${escapeHtml(guides[other.text][lang].blurb)}</p></li>`)
            .join('\n')
        : '';
      const footerGuides = (app) => GUIDES.filter((other) => other.guide === app).map((other) => `              <li>${guideItem(other)}</li>`).join('\n');

      const supportChannels = config.support.channels.length ? channelList(config.support.channels, t) : `<p class="muted">${t('support.noChannels')}</p>`;
      const maintainer = config.maintainer?.name;
      const builtText = maintainer ? t('built.textNamed', { maintainer: escapeHtml(maintainer) }) : t('built.textAnon');

      // The questions on this page, for the page and for search engines.
      const faqPrefix = { home: 'faq', hub: 'hub.faq' }[page.id];
      const faq = guide ? guide.questions.map(({ q, a }) => ({ q: guideLine(q), a: guideLine(a) })) : [];
      for (let i = 1; faqPrefix && lookupOptional(dict, `${faqPrefix}.q${i}`) !== undefined; i++) faq.push({ q: t(`${faqPrefix}.q${i}`), a: t(`${faqPrefix}.a${i}`) });
      const faqItems = faq
        .map(({ q, a }, i) => `        <details class="faq-item" name="faq"${i === 0 ? ' open' : ''}><summary>${q}<span class="faq-sign" aria-hidden="true"></span></summary><div class="faq-answer"><p>${a}</p></div></details>`)
        .join('\n');

      // ------------------------------------------------------ structured data
      const orgId = `${siteUrl}/#organization`;
      const siteId = `${siteUrl}/#website`;
      const avoId = `${siteUrl}/#avo`;
      const hubId = `${siteUrl}/hub/#avo-hub`;
      const organization = {
        '@type': 'Organization',
        '@id': orgId,
        name: 'Avo',
        url: `${siteUrl}/`,
        logo: { '@type': 'ImageObject', url: `${siteUrl}/assets/img/favicon-512.png`, width: 512, height: 512 },
        email: config.contact.email,
        description: stripTags(t('meta.orgDescription')),
        slogan: stripTags(t('meta.slogan')),
        sameAs: [githubUrl],
      };
      const website = {
        '@type': 'WebSite',
        '@id': siteId,
        url: `${siteUrl}/`,
        name: 'Avo',
        alternateName: 'avodroid.com',
        description: stripTags(t('meta.homeDescription')),
        inLanguage: ['en', 'id'],
        publisher: { '@id': orgId },
      };
      const avoApp = {
        '@type': 'SoftwareApplication',
        '@id': avoId,
        name: 'Avo',
        url: homeUrl,
        description: stripTags(t('meta.homeDescription')),
        applicationCategory: 'UtilitiesApplication',
        applicationSubCategory: 'Android app player',
        operatingSystem: 'macOS 15 or later on Apple silicon',
        processorRequirements: 'Apple silicon (M1 or newer)',
        storageRequirements: '10 GB',
        ...(release.available ? { softwareVersion: release.version, downloadUrl, ...(release.size ? { fileSize: release.size.replace(/\s+/g, '') } : {}) } : {}),
        isAccessibleForFree: true,
        license: 'https://www.apache.org/licenses/LICENSE-2.0',
        featureList: stripTags(t('meta.avoFeatureList')).split('; '),
        image: shotUrl('library'),
        screenshot: ['library', 'game-play', 'game-keys', 'settings-graphics'].map(shotUrl),
        offers: { '@type': 'Offer', price: '0', priceCurrency: 'USD', ...(release.available ? { availability: 'https://schema.org/InStock' } : {}) },
        publisher: { '@id': orgId },
        inLanguage: lang,
      };
      const hubApp = {
        '@type': 'SoftwareApplication',
        '@id': hubId,
        name: 'Avo Hub',
        url: hubUrl,
        description: stripTags(t('meta.hubDescription')),
        applicationCategory: 'UtilitiesApplication',
        operatingSystem: 'macOS 15 or later on Apple silicon; Android 11 or later',
        processorRequirements: 'Apple silicon (M1 or newer)',
        ...(hubRelease.available ? { softwareVersion: hubRelease.version, downloadUrl: hubDownloadUrl } : {}),
        ...(hubOpen ? { license: 'https://www.apache.org/licenses/LICENSE-2.0' } : {}),
        image: shotUrl('hub-overview'),
        screenshot: ['hub-overview', 'hub-notifications', 'hub-messages', 'hub-calls', 'hub-files', 'hub-readiness', 'hub-game-link', 'hub-joystick'].map(shotUrl),
        featureList: stripTags(t('meta.hubFeatureList')).split('; '),
        // Free, then Pro by the month and by the year: the launch price for
        // subscriptions started up to its last day, the standard one after.
        offers: [
          { '@type': 'Offer', name: 'Free', price: '0', priceCurrency: 'USD', url: pricingUrl },
          ...['launch', 'standard'].flatMap((tier) =>
            ['month', 'year'].map((period) => {
              const [first, extra] = prices[tier][period];
              const billingDuration = period === 'month' ? 'P1M' : 'P1Y';
              const unit = (price, unitText) => ({ '@type': 'UnitPriceSpecification', price: String(price), priceCurrency: 'USD', billingDuration, referenceQuantity: { '@type': 'QuantitativeValue', value: 1, unitText } });
              return {
                '@type': 'Offer',
                name: `Pro, ${period === 'month' ? 'monthly' : 'yearly'}${tier === 'launch' ? ' (launch price)' : ''}`,
                price: String(first),
                priceCurrency: 'USD',
                url: pricingUrl,
                ...(tier === 'launch' ? { priceValidUntil: prices.launchEnds } : { validFrom: nextDay(prices.launchEnds) }),
                priceSpecification: [unit(first, 'first device'), unit(extra, 'each further device')],
              };
            }),
          ),
        ],
        publisher: { '@id': orgId },
        inLanguage: lang,
      };
      const pageTitle = guide ? guide.title : stripTags(t(page.title));
      const pageDescription = guide ? guide.description : stripTags(t(page.description));
      const onHub = page.id === 'hub' || Boolean(page.hub) || page.guide === 'hub';
      const crumbed = onHub || Boolean(page.avo) || Boolean(guide);
      // When the policy on this page last changed: Avo's or Avo Hub's.
      const policyUpdated = page.avo ? config.legal.updated : legal.updated;
      const webPage = {
        '@type': 'WebPage',
        '@id': `${canonical}#webpage`,
        url: canonical,
        name: pageTitle,
        description: pageDescription,
        inLanguage: lang,
        isPartOf: { '@id': siteId },
        about: { '@id': onHub ? hubId : avoId },
        primaryImageOfPage: { '@type': 'ImageObject', url: `${siteUrl}/assets/img/og/${page.og}-${lang}.jpg`, width: 1200, height: 630 },
        ...(page.legal ? { dateModified: policyUpdated } : {}),
        ...(guide ? { datePublished: guideDoc.published, dateModified: guideDoc.updated } : {}),
        ...(crumbed ? { breadcrumb: { '@id': `${canonical}#breadcrumb` } } : {}),
      };
      // Avo › Avo Hub › its page or guide, or Avo › one of Avo's policies or guides.
      const crumbs = [
        [stripTags(t('meta.breadcrumbHome')), homeUrl],
        ...(onHub ? [['Avo Hub', hubUrl]] : []),
        ...(page.avo ? [[policy.title, canonical]] : page.hub ? [[stripTags(t(`hubLegal.${page.hub}`)), canonical]] : guide ? [[guide.name, canonical]] : []),
      ];
      const breadcrumb = {
        '@type': 'BreadcrumbList',
        '@id': `${canonical}#breadcrumb`,
        itemListElement: crumbs.map(([name, item], i) => ({ '@type': 'ListItem', position: i + 1, name, item })),
      };
      const article = guide
        ? [{
            '@type': 'Article',
            '@id': `${canonical}#article`,
            headline: stripTags(guideLine(guide.heading)).replace(/\.$/, ''),
            description: pageDescription,
            image: [shotUrl(guideDoc.picture)],
            datePublished: guideDoc.published,
            dateModified: guideDoc.updated,
            inLanguage: lang,
            author: { '@id': orgId },
            publisher: { '@id': orgId },
            about: { '@id': onHub ? hubId : avoId },
            mainEntityOfPage: { '@id': `${canonical}#webpage` },
          }]
        : [];
      // The product pages carry their app; the pricing page Avo Hub's offers; a guide its article; a policy only itself.
      const app = page.id === 'home' ? [avoApp] : page.id === 'hub' || page.id === 'hub-pricing' ? [hubApp] : [];
      const graph = page.id === '404'
        ? [organization, website]
        : [
            organization,
            website,
            webPage,
            ...app,
            ...article,
            ...(crumbed ? [breadcrumb] : []),
            ...(faq.length
              ? [{
                  '@type': 'FAQPage',
                  '@id': `${canonical}#faq`,
                  inLanguage: lang,
                  isPartOf: { '@id': `${canonical}#webpage` },
                  // Links in the answers lead to the same place from the data as from the page.
                  mainEntity: faq.map(({ q, a }) => ({ '@type': 'Question', name: stripTags(q), acceptedAnswer: { '@type': 'Answer', text: a.replace(/href="([^"]+)"/g, (m, href) => `href="${new URL(href.replace(/&amp;/g, '&'), canonical).href}"`) } })),
                }]
              : []),
          ];
      const jsonLd = { '@context': 'https://schema.org', '@graph': graph };

      const ogName = `${page.og}-${lang}.jpg`;
      const ctx = {
        page: `${guide ? `src/guides/${page.text}.json` : page.template} (${lang})`,
        // A guide closes as its app's own page does.
        partials: guide ? { ...partials, 'guide-closing': partials[`closing-${page.guide}`] } : partials,
        text: (key) => t(key),
        picture,
        vars: {
          lang,
          otherLang: other,
          root,
          title: pageTitle,
          ogTitle: guide ? guide.title : stripTags(t(page.ogTitle ?? page.title)),
          description: pageDescription,
          robots: is404 ? 'noindex' : 'index, follow, max-image-preview:large',
          author: 'Avo',
          csp,
          canonical,
          ogLocale: lang === 'en' ? 'en_US' : 'id_ID',
          ogLocaleAlt: lang === 'en' ? 'id_ID' : 'en_US',
          ogImage: `${siteUrl}/assets/img/og/${ogName}`,
          ogAlt: stripTags(t(page.ogAlt)),
          cssVersion,
          jsVersion,
          homeHref: hrefTo(homePath),
          hubHref: hrefTo(hubPath),
          langHref: counterpart !== null ? hrefTo(counterpart) : hrefTo(lang === 'en' ? 'id/' : ''),
          githubUrl,
          blobUrl,
          contactEmail: config.contact.email,
          hubPricingUrl: hrefTo(hubPagePath('pricing')),
          hubTermsUrl: hrefTo(hubPagePath('terms')),
          hubPrivacyUrl: hrefTo(hubPagePath('privacy')),
          hubRefundsUrl: hrefTo(hubPagePath('refunds')),
          avoTermsUrl: hrefTo(avoPagePath('terms')),
          avoPrivacyUrl: hrefTo(avoPagePath('privacy')),
          accountUrl,
          // Ideas & Bugs, Avo Hub's public board, on the account's own address.
          hubIdeasUrl: `${accountUrl}ideas${lang === 'id' ? '?lang=id' : ''}`,
          proMonthUrl: `${accountUrl}?pro=month`,
          proYearUrl: `${accountUrl}?pro=year`,
          launchEndsAt: launchEnd,
          legalTitle: policy?.title ?? '',
          legalUpdated: stripTags(t('hubLegal.updated', { date: escapeHtml(longDate(policyUpdated)) })),
          guideChecked: guide ? stripTags(t('guide.checked', { date: escapeHtml(longDate(guideDoc.updated)) })) : '',
          guideHeading: guide?.heading ?? '',
          guideParentHref: page.guide === 'hub' ? hrefTo(hubPath) : hrefTo(homePath),
          guideParentName: page.guide === 'hub' ? 'Avo Hub' : 'Avo',
          guideName: guide?.name ?? '',
          dmgName: release.available && release.version ? `Avo ${release.version}` : 'Avo',
          otherNotFound: stripTags(lookup(dicts[other], 'notFound.title', other)),
          otherHomeHref: hrefTo(other === 'en' ? '' : 'id/'),
          otherHomeLabel: stripTags(lookup(dicts[other], 'notFound.home', other)),
        },
        html: {
          navItems: navItems
            .map(([href, label, current]) => `        <li><a href="${escapeHtml(href)}"${current ? ` aria-current="${current}"` : ''}>${label}</a></li>`)
            .join('\n'),
          // Not on the 404 page: it stands for no address of its own.
          addresses: is404
            ? ''
            : [
                `<link rel="canonical" href="${escapeHtml(canonical)}">`,
                ...LANGS.map((alt) => `<link rel="alternate" hreflang="${alt}" href="${escapeHtml(`${siteUrl}/${page.paths[alt]}`)}">`),
                `<link rel="alternate" hreflang="x-default" href="${escapeHtml(`${siteUrl}/${page.paths.en}`)}">`,
              ].join('\n'),
          headerAction,
          heroPreload,
          heroCtas,
          releaseFacts,
          sizeFigure,
          ctaButtons,
          hubStatus,
          hubCtas,
          hubGetCtas,
          hubFactOpen: hubOpen ? `<li>${t('hub.hero.factOpen')}</li>` : '',
          hubOpenText: hubOpen ? `<p>${t('hub.avo.openText')}</p>` : '',
          hubGetTitle: t(hubRelease.available ? 'hub.get.titleReleased' : 'hub.get.titleUnreleased'),
          hubGetText: t(hubRelease.available ? 'hub.get.textReleased' : hubOpen ? 'hub.get.textUnreleased' : 'hub.get.textUnreleasedPrivate'),
          faqItems,
          supportChannels,
          builtText,
          copyright: t('footer.copyright', { year }),
          fontPreloads: fontSet.preload
            .map((file) => `<link rel="preload" href="${escapeHtml(`${root}assets/fonts/${file}`)}" as="font" type="font/woff2" crossorigin>`)
            .join('\n'),
          jsonLd: scriptJson(jsonLd),
          hubTabs,
          avoTabs,
          pricingHeadline: t('hubPricing.headline', pricesNow),
          pricingFigure: pricesNow.firstMonth,
          pricingExtra: t('hubPricing.proExtra', pricesNow),
          pricingYear: t('hubPricing.proYear', pricesNow),
          launchShown: shown('launch'),
          pricingRows,
          footerAvoGuides: footerGuides('avo'),
          footerHubGuides: footerGuides('hub'),
          guideLead: guide ? guideLine(guide.lead) : '',
          guidePicture: guide ? pictureOf(guideDoc.picture, guide.pictureAlt, 'guide', 'eager') : '',
          guideCtas: guide
            ? page.guide === 'hub'
              ? `<p class="cta-row"><a class="btn btn-primary" href="${escapeHtml(hubDownloadUrl)}">${icon('down')}${t('guide.hubCta')}</a><a class="text-link" href="${escapeHtml(hrefTo(hubPath))}">${t('guide.hubMore')}${icon('arrow')}</a></p>\n<p class="cta-meta">${t('hub.downloadMeta')}</p>`
              : `<p class="cta-row"><a class="btn btn-primary" href="${escapeHtml(downloadUrl)}">${icon('down')}${t('guide.avoCta')}</a><a class="text-link" href="${escapeHtml(hrefTo(homePath))}">${t('guide.avoMore')}${icon('arrow')}</a></p>\n<p class="cta-meta">${releaseLine}</p>`
            : '',
          guideToc,
          guideSections,
          moreGuides,
          legalLead: policy ? legalLine(policy.lead) : '',
          legalToc,
          legalSections,
        },
      };
      const html = render(template, ctx);
      const leftover = html.match(/\{\{[^}]*\}\}/);
      if (leftover) throw new Error(`unrendered "${leftover[0]}" in ${ctx.page}`);
      const target = path.join(outDir, outPath);
      await mkdir(path.dirname(target), { recursive: true });
      await writeFile(target, html);
      written.push(outPath);
      if (!is404) imageEntries[`${page.id}:${lang}`] = [...new Map(pictures.map((p) => [p.loc, p])).values()];
    }
  }

  // Search engines and browsers: every page in both languages, each with its
  // alternates and the screenshots on it.
  const urls = PAGES.filter((p) => p.id !== '404');
  const sitemap = [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml" xmlns:image="http://www.google.com/schemas/sitemap-image/1.1">',
    ...urls.flatMap((p) => {
      // A policy and a guide say themselves when they last changed; the other pages by the words and template they are made from.
      const lastmod = p.guide ? guides[p.text].updated : p.legal ? (p.avo ? config.legal : config.hub.legal).updated : lastChanged([`src/pages/${p.template}`, 'src/i18n']);
      return LANGS.map((lang) =>
        [
          '  <url>',
          `    <loc>${escapeHtml(`${siteUrl}/${p.paths[lang]}`)}</loc>`,
          `    <lastmod>${lastmod}</lastmod>`,
          ...LANGS.map((alt) => `    <xhtml:link rel="alternate" hreflang="${alt}" href="${escapeHtml(`${siteUrl}/${p.paths[alt]}`)}"/>`),
          `    <xhtml:link rel="alternate" hreflang="x-default" href="${escapeHtml(`${siteUrl}/${p.paths.en}`)}"/>`,
          ...(imageEntries[`${p.id}:${lang}`] || []).map((img) => `    <image:image><image:loc>${escapeHtml(img.loc)}</image:loc></image:image>`),
          '  </url>',
        ].join('\n'),
      );
    }),
    '</urlset>',
    '',
  ].join('\n');
  await writeFile(path.join(outDir, 'sitemap.xml'), sitemap);
  await writeFile(path.join(outDir, 'llms.txt'), llmsText({ config, siteUrl, githubUrl, dict: dicts.en, guides }));
  await writeFile(path.join(outDir, 'robots.txt'), `User-agent: *\nAllow: /\n\nSitemap: ${siteUrl}/sitemap.xml\n`);
  await writeFile(
    path.join(outDir, 'site.webmanifest'),
    `${JSON.stringify(
      {
        name: 'Avo',
        short_name: 'Avo',
        description: stripTags(lookup(dicts.en, 'meta.homeDescription', 'en')),
        lang: 'en',
        start_url: './',
        display: 'browser',
        background_color: '#0a1108',
        theme_color: '#0a1108',
        icons: [
          { src: 'assets/img/favicon-192.png', sizes: '192x192', type: 'image/png' },
          { src: 'assets/img/favicon-512.png', sizes: '512x512', type: 'image/png' },
        ],
      },
      null,
      2,
    )}\n`,
  );
  if (updateFeed) await writeFile(path.join(outDir, 'hub/appcast.xml'), updateFeed);
  await writeFile(path.join(outDir, '.nojekyll'), '');
  await cp(path.join(ROOT, 'src/assets/img/favicon.ico'), path.join(outDir, 'favicon.ico'));

  const previous = `${finalDir}.previous-${process.pid}`;
  await rm(previous, { recursive: true, force: true });
  await rename(finalDir, previous).catch(() => {});
  await rename(outDir, finalDir);
  await rm(previous, { recursive: true, force: true });
  outDir = finalDir;

  log(`built ${written.length} pages into ${path.relative(process.cwd(), outDir) || '.'} (typefaces ${fontSet.letter}: ${fontSet.label}; css ${cssVersion}, js ${jsVersion})`);
  if (placeholders.length) {
    log(`\nsite.config.mjs still has ${placeholders.length} placeholder(s) to fill in before deploying:`);
    for (const p of placeholders) log(`  - ${p}`);
  }
  return { outDir, pages: written, placeholders, basePath, fonts: fontSetName(config.fonts) };
}

// ---------------------------------------------------------------------- cli

function parseArgs(argv) {
  const args = { strict: false, quiet: false, overrides: {} };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--strict') args.strict = true;
    else if (arg === '--quiet') args.quiet = true;
    else if (arg === '--out') args.outDir = path.resolve(argv[++i]);
    else if (arg === '--site-url') args.overrides = mergeDeep(args.overrides, { siteUrl: argv[++i] });
    else if (arg === '--fonts') args.overrides = mergeDeep(args.overrides, { fonts: argv[++i] });
    else if (arg === '-h' || arg === '--help') {
      console.log('usage: node tools/build.mjs [--strict] [--out DIR] [--site-url URL] [--fonts SET] [--quiet]');
      process.exit(0);
    } else throw new Error(`unknown argument ${arg}`);
  }
  return args;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    await build(parseArgs(process.argv.slice(2)));
  } catch (error) {
    console.error(`build failed: ${error.message}`);
    process.exit(1);
  }
}
