#!/usr/bin/env node
/**
 * Lightweight fallback HTTP server that exposes the last lines of recent log files
 * (catalog, manager, storage, db) when the main Manager is unavailable.
 * Read-only. Intended to be started by startup.sh; deactivate via ENABLE_FALLBACK_LOG_SERVER=false.
 */
const http = require('http')
const fs = require('fs')
const path = require('path')

const LOG_DIR = process.env.LOG_DIR || '/data/log'
const PORT = parseInt(process.env.FALLBACK_PORT || process.env.MANAGER_PORT || '3032', 10)
const HOST = process.env.FALLBACK_HOST || '0.0.0.0'
const MANAGER_PREFIX = (process.env.MANAGER_PREFIX || 'manager').replace(/^\/+|\/+$/g, '')
const LINES_DEFAULT = Math.max(1, parseInt(process.env.FALLBACK_LINES_DEFAULT || '200', 10))
const LINES_MAX = Math.max(LINES_DEFAULT, parseInt(process.env.FALLBACK_LINES_MAX || '2000', 10))

const ALLOWLIST = {
  catalog: { dir: 'catalog', pattern: /^RudiCatalog\..*\.jslog$/ },
  manager: { dir: 'manager', pattern: /^RudiManager\..*\.jslog$/ },
  storage: { dir: 'storage', pattern: /^RudiStorage.*\.jslog$/ },
  db: { dir: 'db', pattern: /^mongo-.*\.log$/ },
}

function listLatestLogFile(folderKey) {
  const cfg = ALLOWLIST[folderKey]
  if (!cfg) return null
  const dirPath = path.resolve(LOG_DIR, cfg.dir)
  const logRoot = path.resolve(LOG_DIR)
  if (!dirPath.startsWith(logRoot + path.sep) && dirPath !== logRoot) return null
  let entries
  try {
    entries = fs.readdirSync(dirPath, { withFileTypes: true })
  } catch (_e) {
    return null
  }
  const candidates = []
  for (const ent of entries) {
    if (!ent.isFile()) continue
    if (!cfg.pattern.test(ent.name)) continue
    const full = path.join(dirPath, ent.name)
    try {
      const st = fs.statSync(full)
      candidates.push({ full, name: ent.name, mtimeMs: st.mtimeMs, size: st.size })
    } catch (_e) {
      // skip
    }
  }
  if (candidates.length === 0) return null
  candidates.sort((a, b) => b.mtimeMs - a.mtimeMs)
  return candidates[0]
}

function readLastLines(filePath, maxLines) {
  let buf
  try {
    buf = fs.readFileSync(filePath)
  } catch (e) {
    throw new Error('cannot read file: ' + (e && e.message ? e.message : String(e)))
  }
  const text = buf.toString('utf8')
  const lines = text.split(/\r?\n/)
  // drop trailing empty line from final newline
  if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop()
  const start = Math.max(0, lines.length - maxLines)
  return { totalLines: lines.length, lines: lines.slice(start) }
}

function sendJson(res, status, obj) {
  const body = JSON.stringify(obj, null, 2)
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  })
  res.end(body + '\n')
}

function htmlPage() {
  const folders = Object.keys(ALLOWLIST)
  const base = '/' + MANAGER_PREFIX
  const links = folders
    .map(
      (f) =>
        `<li><a href="${base}/logs/${f}">${base}/logs/${f}</a> (default ${LINES_DEFAULT} lines, ?lines=... up to ${LINES_MAX})</li>`
    )
    .join('\n      ')
  return `<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>RUDI fallback logs</title></head>
<body>
  <h1>RUDI fallback log server</h1>
  <p>Manager appears down/unavailable. This server exposes recent log tails (read-only).</p>
  <p><strong>LOG_DIR</strong>: ${LOG_DIR}</p>
  <h2>Endpoints</h2>
  <ul>
      ${links}
  </ul>
  <p>Example: <code>${base}/logs/catalog?lines=400</code></p>
</body>
</html>
`
}

const server = http.createServer((req, res) => {
  const u = new URL(req.url || '/', 'http://localhost')
  const base = '/' + MANAGER_PREFIX
  if (u.pathname === base || u.pathname === base + '/' || u.pathname === base + '/index.html') {
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' })
    res.end(htmlPage())
    return
  }
  const logsPrefix = base + '/logs/'
  if (u.pathname.startsWith(logsPrefix)) {
    const folder = u.pathname.slice(logsPrefix.length).replace(/\/+$/, '')
    if (!folder || !/^[a-z]+$/.test(folder)) {
      sendJson(res, 404, { error: 'not found', hint: `try GET ${base}/ or GET ${base}/logs/<catalog|manager|storage|db>` })
      return
    }
    if (!ALLOWLIST[folder]) {
      sendJson(res, 404, { error: 'unknown folder', folder, allowed: Object.keys(ALLOWLIST) })
      return
    }
    let lines = LINES_DEFAULT
    const qLines = u.searchParams.get('lines')
    if (qLines !== null) {
      const n = parseInt(qLines, 10)
      if (!Number.isFinite(n) || n < 1) {
        sendJson(res, 400, { error: 'invalid lines (must be a positive integer)' })
        return
      }
      lines = Math.min(n, LINES_MAX)
    }
    const latest = listLatestLogFile(folder)
    if (!latest) {
      sendJson(res, 404, { error: 'no log file found', folder, dir: path.join(LOG_DIR, ALLOWLIST[folder].dir) })
      return
    }
    try {
      const tail = readLastLines(latest.full, lines)
      sendJson(res, 200, {
        folder,
        file: latest.name,
        pathHint: path.join(ALLOWLIST[folder].dir, latest.name),
        linesRequested: lines,
        totalLinesInFile: tail.totalLines,
        returnedLines: tail.lines.length,
        content: tail.lines.join('\n'),
      })
    } catch (e) {
      sendJson(res, 500, { error: 'failed to read log', folder, file: latest.name, message: e.message || String(e) })
    }
    return
  }
  sendJson(res, 404, { error: 'not found', hint: `try GET ${base}/ or GET ${base}/logs/<catalog|manager|storage|db>` })
})

server.listen(PORT, HOST, () => {
  console.log(`[fallback-log-server] listening on http://${HOST}:${PORT} base=/${MANAGER_PREFIX} LOG_DIR=${LOG_DIR}`)
})

server.on('error', (err) => {
  console.error('[fallback-log-server] server error:', err && err.message ? err.message : err)
  process.exit(1)
})
