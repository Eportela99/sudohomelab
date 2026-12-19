import { useLayoutEffect, useRef, useState } from 'react'
import { PLATFORMS, GITHUB_REPO, SCRIPT_BASE, platformById, placeholderScript, scriptPath } from '../data/platforms'
import { downloadText, usePlatform } from '../hooks'
import { AppIcon, CopyButton, Icon } from './Bits'

// Segmented control with a sliding highlight.
export function PlatformSwitcher({ supported = PLATFORMS.map((p) => p.id), compact }) {
  const { platform, setPlatform } = usePlatform()
  const wrap = useRef()
  const [pill, setPill] = useState({ left: 0, width: 0 })

  useLayoutEffect(() => {
    const measure = () => {
      const el = wrap.current?.querySelector(`[data-p="${platform}"]`)
      if (el) setPill({ left: el.offsetLeft, width: el.offsetWidth })
    }
    measure()
    window.addEventListener('resize', measure)
    return () => window.removeEventListener('resize', measure)
  }, [platform, compact])

  return (
    <div className={`pswitch ${compact ? 'compact' : ''}`} ref={wrap} role="tablist">
      <span className="pswitch-pill" style={{ transform: `translateX(${pill.left}px)`, width: pill.width }} />
      {PLATFORMS.map((p) => {
        const ok = supported.includes(p.id)
        return (
          <button key={p.id} data-p={p.id} role="tab" aria-selected={platform === p.id} className={`pswitch-btn ${platform === p.id ? 'on' : ''} ${ok ? '' : 'na'}`} onClick={() => setPlatform(p.id)} title={ok ? p.name : `${p.name}: not supported`}>
            <AppIcon icon={p.icon} name={p.short} size={18} />
            <span>{compact ? p.short : p.name}</span>
          </button>
        )
      })}
    </div>
  )
}

// Light syntax highlighting for one-line shell commands.
function highlight(cmd) {
  return cmd.split(/(\s+)/).map((tok, i) => {
    let cls = ''
    if (/https?:\/\//.test(tok)) cls = 'tk-url'
    else if (/^(curl|bash|sudo|irm|iex|&)$/.test(tok.replace(/[^a-z&]/g, ''))) cls = 'tk-bin'
    else if (/^--?[A-Za-z]/.test(tok)) cls = 'tk-flag'
    else if (tok === '|') cls = 'tk-pipe'
    return (
      <span key={i} className={cls}>
        {tok}
      </span>
    )
  })
}

// available: platforms whose script is already published (undefined = none yet).
// folder: repo project folder (e.g. Media_Stack) · script: file name without extension
// notes: optional { uninstall, purge, safe } to replace the media-stack wording.
export function InstallBox({ name, folder, script, supported, available, flags = [], accent, notes = {} }) {
  const { platform, setPlatform } = usePlatform()
  const p = platformById[platform]
  const ok = supported.includes(platform)
  const path = scriptPath(folder, p, script)
  const filename = `${script}-${p.id}.${p.ext}`
  const published = available?.includes(platform)
  // Published scripts get three commands: install, uninstall, uninstall + delete settings.
  const [action, setAction] = useState('install')
  const ACTIONS = [
    { id: 'install', label: 'Install', flags, note: null },
    { id: 'uninstall', label: 'Uninstall', flags: [['uninstall', true]],
      note: notes.uninstall || 'Removes the apps but keeps their settings, so reinstalling brings back your logins and wiring.' },
    { id: 'purge', label: 'Uninstall + delete settings', flags: [['uninstall', true], ['purge', true]],
      note: notes.purge || 'Removes the apps and deletes their settings, logins and API keys.' },
  ]
  const current = published ? ACTIONS.find((a) => a.id === action) : ACTIONS[0]
  const shown = p.cmd(path, current.flags)
  const danger = current.id !== 'install'

  // Published scripts are fetched from GitHub (raw URLs allow CORS); others get a placeholder.
  const download = async () => {
    if (published) {
      try {
        const res = await fetch(`${SCRIPT_BASE}/${path}`)
        if (res.ok) return downloadText(filename, await res.text())
      } catch {
        /* fall through to placeholder */
      }
    }
    downloadText(filename, placeholderScript(p, name, path))
  }

  return (
    <div className="install" style={{ '--accent': accent }}>
      <PlatformSwitcher supported={supported} compact />
      {ok ? (
        <>
          {published && (
            <div className="actions" role="tablist" aria-label="What to do">
              {ACTIONS.map((a) => (
                <button key={a.id} role="tab" aria-selected={action === a.id} className={`action ${a.id !== 'install' ? 'danger' : ''} ${action === a.id ? 'on' : ''}`} onClick={() => setAction(a.id)}>
                  {a.id === 'install' ? <Icon.Download /> : <Icon.Trash />} {a.label}
                </button>
              ))}
            </div>
          )}
          <div className={`cmd ${danger ? 'danger' : ''}`} key={platform + shown}>
            <span className="cmd-shell">{p.shell === 'powershell' ? 'PS>' : '$'}</span>
            <code className="cmd-text">{highlight(shown)}</code>
            <CopyButton text={shown} />
          </div>
          {danger && (
            <p className="uninstall-note">
              {current.note} <strong>{notes.safe || 'Your media is never deleted.'}</strong> It asks before removing anything.
            </p>
          )}
          {available?.length > 0 && !available.includes(platform) && (
            <div className="install-soon">
              The {p.name} script is coming soon. Ready now on: {available.map((id) => platformById[id].name).join(', ')}.
            </div>
          )}
          <div className="install-foot">
            <span className="install-note">
              <AppIcon icon={p.icon} name={p.short} size={14} /> {p.note}
            </span>
            <span className="install-actions">
              <button className="btn-ghost sm" onClick={download}>
                <Icon.Download /> Download .{p.ext}
              </button>
              <a className="btn-ghost sm" href={`${GITHUB_REPO}/blob/main/${path}`} target="_blank" rel="noreferrer">
                <Icon.GitHub /> Source
              </a>
            </span>
          </div>
        </>
      ) : (
        <div className="install-na">
          <strong>{name} isn’t supported on {p.name}.</strong>
          <span>
            Available on:{' '}
            {supported.map((id) => (
              <button key={id} className="link" onClick={() => setPlatform(id)}>
                {platformById[id].name}
              </button>
            ))}
          </span>
        </div>
      )}
    </div>
  )
}

const OFFICIAL_WHERE = {
  proxmox: 'Run in the Proxmox host shell (root).',
  linux: 'Ubuntu / Debian, with Docker installed.',
  truenas: 'In the TrueNAS web interface.',
  windows: 'PowerShell, with Docker Desktop running.',
  macos: 'Terminal, with Docker Desktop or OrbStack running.',
}

// Apps installed with their project's own method (no sudo homelab script).
// official: { site, docs, how: { <platform>: { cmd } | { steps: [..] } }, note }
export function OfficialInstall({ app, accent }) {
  const { platform, setPlatform } = usePlatform()
  const p = platformById[platform]
  const how = app.official.how[platform]
  return (
    <div className="install" style={{ '--accent': accent }}>
      <PlatformSwitcher supported={app.platforms} compact />
      {how ? (
        <>
          {how.cmd && (
            <div className="cmd" key={platform + how.cmd}>
              <span className="cmd-shell">{p.shell === 'powershell' ? 'PS>' : '$'}</span>
              <code className="cmd-text">{highlight(how.cmd)}</code>
              <CopyButton text={how.cmd} />
            </div>
          )}
          {how.steps && (
            <ol className="install-steps">
              {how.steps.map((s) => (
                <li key={s}>{s}</li>
              ))}
            </ol>
          )}
          <p className="install-official">{how.note || app.official.note}</p>
          <div className="install-foot">
            <span className="install-note">
              <AppIcon icon={p.icon} name={p.short} size={14} /> {how.where || OFFICIAL_WHERE[platform]}
            </span>
            <span className="install-actions">
              <a className="btn-ghost sm" href={app.official.docs} target="_blank" rel="noreferrer">
                <Icon.Arrow /> Official docs
              </a>
              <a className="btn-ghost sm" href={app.official.site} target="_blank" rel="noreferrer">
                <Icon.Arrow /> Website
              </a>
            </span>
          </div>
        </>
      ) : (
        <div className="install-na">
          <strong>{app.name} isn’t supported on {p.name}.</strong>
          <span>
            Available on:{' '}
            {app.platforms.map((id) => (
              <button key={id} className="link" onClick={() => setPlatform(id)}>
                {platformById[id].name}
              </button>
            ))}
          </span>
        </div>
      )}
    </div>
  )
}

// ── Per-app engine installs ───────────────────────────────────────────────
// One script per platform, forever: the app id is an argument, not a path.
// That is the whole point of core/engine.sh -- `--app=jellyfin` runs the same
// generic installer with Jellyfin's manifest loaded.
const ADAPTER = { linux: 'linux/app.sh', proxmox: 'proxmox/app.sh', truenas: 'truenas/app.sh' }
// Locked 2026-12-17: the per-app catalog is Linux, TrueNAS and Proxmox only.
const ENGINE_PLATFORMS = ['proxmox', 'linux', 'truenas']

const MODE_LABEL = { compose: 'Docker', native: 'System service' }
// Reads inside a sentence, where the button label does not: "verified ... as a
// Docker container", not "as docker".
const MODE_PHRASE = { compose: 'a Docker container', native: 'a system service' }

export function EngineInstall({ app, accent }) {
  const m = app.manifest
  const { platform, setPlatform } = usePlatform()
  const [wanted, setWanted] = useState(null)
  const [action, setAction] = useState('install')

  const p = platformById[platform]
  const onEngine = ENGINE_PLATFORMS.includes(platform)

  // Which recipes this platform can run. TrueNAS is containers only and that is
  // not a gap: SCALE mounts its root dataset read-only, so there is nowhere to
  // install a service. Proxmox defaults to native -- one LXC per app -- and
  // falls back to Docker-in-LXC for the apps with no native path.
  const choices = !onEngine ? [] : platform === 'truenas' ? ['compose'] : m.install.native ? ['native', 'compose'] : ['compose']
  const platformDefault = platform === 'proxmox' ? 'native' : 'compose'

  // The harness writes `tested`, nothing else does. An untested platform/mode
  // gets no command: that is rule 4, and it is why this reads the data instead
  // of a hand-kept list.
  const t = m.tested?.[platform]
  const passed = t && t.result === 'pass' ? (t.modes || []).filter((c) => choices.includes(c)) : []

  // Open on a recipe that actually has a command. Pi-hole is the case in point:
  // native is its primary method and Docker is the alternative, so defaulting
  // Linux to Docker showed "not verified" on an app that installs fine one tab
  // over. An explicit choice always wins, even an untested one -- saying so is
  // the point of the panel.
  const mode = choices.includes(wanted)
    ? wanted
    : passed.includes(platformDefault)
      ? platformDefault
      : passed[0] || (choices.includes(platformDefault) ? platformDefault : choices[0])
  const verified = passed.includes(mode)

  const flags = [['app', app.id]]
  // native is implicit on Proxmox and impossible on TrueNAS, so the flag is
  // only ever needed to ASK for something other than the platform's default.
  if (mode === 'native' && platform === 'linux') flags.push(['native', true])
  if (mode === 'compose' && platform === 'proxmox' && m.install.native) flags.push(['docker', true])
  if (action !== 'install') flags.push(['uninstall', true])
  if (action === 'purge') flags.push(['purge', true])

  const shown = onEngine ? p.cmd(ADAPTER[platform], flags) : ''
  const danger = action !== 'install'
  const verifiedElsewhere = Object.entries(m.tested || {})
    .filter(([, v]) => v && v.result === 'pass')
    .map(([id]) => id)

  if (!onEngine) {
    return (
      <div className="install" style={{ '--accent': accent }}>
        <PlatformSwitcher supported={ENGINE_PLATFORMS} compact />
        <div className="install-na">
          <strong>{app.name} installs on Linux, TrueNAS and Proxmox.</strong>
          <span>
            Windows and macOS aren’t part of the app catalog. Pick{' '}
            {ENGINE_PLATFORMS.map((id) => (
              <button key={id} className="link" onClick={() => setPlatform(id)}>
                {platformById[id].name}
              </button>
            ))}
          </span>
        </div>
      </div>
    )
  }

  return (
    <div className="install" style={{ '--accent': accent }}>
      <PlatformSwitcher supported={ENGINE_PLATFORMS} compact />

      {choices.length > 1 && (
        <div className="actions" role="tablist" aria-label="How to install it">
          {choices.map((c) => (
            <button key={c} role="tab" aria-selected={mode === c} className={`action ${mode === c ? 'on' : ''}`} onClick={() => setWanted(c)}>
              {MODE_LABEL[c]}
            </button>
          ))}
        </div>
      )}

      {verified ? (
        <>
          <div className="actions" role="tablist" aria-label="What to do">
            {['install', 'uninstall', 'purge'].map((a) => (
              <button key={a} role="tab" aria-selected={action === a} className={`action ${a !== 'install' ? 'danger' : ''} ${action === a ? 'on' : ''}`} onClick={() => setAction(a)}>
                {a === 'install' ? <Icon.Download /> : <Icon.Trash />}
                {a === 'install' ? 'Install' : a === 'uninstall' ? 'Uninstall' : 'Uninstall + delete data'}
              </button>
            ))}
          </div>
          <div className={`cmd ${danger ? 'danger' : ''}`} key={platform + shown}>
            <span className="cmd-shell">$</span>
            <code className="cmd-text">{highlight(shown)}</code>
            <CopyButton text={shown} />
          </div>
          {danger && (
            <p className="uninstall-note">
              {action === 'purge'
                ? m.uninstall.purge || 'Removes the app and deletes its data.'
                : m.uninstall.keep || 'Removes the app and keeps its data, so installing again brings it back as it was.'}{' '}
              {m.uninstall.safe && <strong>{m.uninstall.safe}</strong>} It asks before removing anything.
            </p>
          )}
          <p className="install-verified">
            ✓ Verified on {p.name} as {MODE_PHRASE[mode]} on {t.date} by <code>tools/smoke-test.py</code>.
          </p>
        </>
      ) : (
        <div className="install-soon">
          <strong>Not verified on {p.name} yet{choices.length > 1 ? ` as ${MODE_PHRASE[mode]}` : ''}.</strong>{' '}
          {verifiedElsewhere.length > 0 ? (
            <>
              Verified on:{' '}
              {verifiedElsewhere.map((id) => (
                <button key={id} className="link" onClick={() => setPlatform(id)}>
                  {platformById[id].name}
                </button>
              ))}
              . A command appears here once the smoke test passes on {p.name}.
            </>
          ) : (
            <>No platform has passed the smoke test yet, so there is no install command to give you.</>
          )}
        </div>
      )}

      {platform === 'proxmox' && !m.install.native && (
        <p className="install-official">
          No native install exists for {app.name}: {m.install.reason} It runs in Docker inside the container instead, and the installer says so before it starts.
        </p>
      )}
      {platform === 'truenas' && (
        <p className="install-official">
          TrueNAS runs it as a Custom App with its settings in <code>&lt;pool&gt;/apps/{app.id}</code>. A system install isn’t possible on SCALE — its root dataset is read-only.
        </p>
      )}

      <div className="install-foot">
        <span className="install-note">
          <AppIcon icon={p.icon} name={p.short} size={14} /> {p.note}
        </span>
        <span className="install-actions">
          <a className="btn-ghost sm" href={`${GITHUB_REPO}/blob/main/apps/${app.id}/app.yaml`} target="_blank" rel="noreferrer">
            <Icon.GitHub /> Manifest
          </a>
          <a className="btn-ghost sm" href={`${GITHUB_REPO}/blob/main/${ADAPTER[platform]}`} target="_blank" rel="noreferrer">
            <Icon.GitHub /> Installer
          </a>
        </span>
      </div>
    </div>
  )
}
