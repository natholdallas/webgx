import { api, Config } from '@sdk/client/usr'

type OAuthProvider = 'google' | 'github'
type OAuthMode = 'login' | 'bind'

export const useAppStore = defineStore('app', () => {
  const cfg = ref<Config>(inst(Config))
  const loaded = ref(false)

  // Fetch the public backend config once (login providers, media base).
  // Failures are non-fatal: the page still renders, OAuth buttons just stay hidden.
  async function $load() {
    if (loaded.value) return
    try {
      const data = await api.config.find({ meta: { silent: true } })
      Object.assign(cfg.value, data)
      loaded.value = true
    } catch {
      loaded.value = false
    }
  }

  // Resolve a stored media path (or already-absolute URL) to a full URL using
  // the backend-provided media base (custom domain or same-origin route).
  function mediaUrl(path: string): string {
    if (!path) return ''
    if (/^https?:\/\//.test(path)) return path
    const apiBase = (useRuntimeConfig().public.apiBase || '').replace(/\/+$/, '')
    // Media.URL already carries the media route (e.g. /media/2026/07/x.png), so
    // an absolute path must not be prefixed with the media base again.
    if (path.startsWith('/')) return `${apiBase}${path}`
    const base = (cfg.value.media || '/media').trim().replace(/\/+$/, '')
    if (/^https?:\/\//.test(base)) return `${base}/${path.replace(/^\/+/, '')}`
    const route = base.startsWith('/') ? base : `/${base}`
    return `${apiBase}${route}/${path.replace(/^\/+/, '')}`
  }

  // Build a provider authorization URL. state carries a per-request nonce so a
  // forged callback (login CSRF) cannot bind an attacker's account. A provider
  // the backend did not advertise, or one missing its client id/redirect URI,
  // yields '' so the caller stays on the page instead of opening a dead redirect.
  function oauthAuthURL(provider: OAuthProvider, mode: OAuthMode): string {
    const p = cfg.value.oauth?.[provider]
    if (!p?.clientId || !p?.redirectUri) return ''
    const nonce =
      crypto.randomUUID?.() ??
      Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, '0')).join('')
    // Keyed by provider and mode: clicking Google and then GitHub in the same
    // tab must not overwrite the nonce the first callback is checked against.
    sessionStorage.setItem(`oauth:${provider}:${mode}`, nonce)
    const state = `${mode}:${nonce}`
    if (provider === 'google') {
      const q = new URLSearchParams({
        client_id: p.clientId,
        redirect_uri: p.redirectUri,
        response_type: 'code',
        scope: 'openid email profile',
        prompt: 'select_account',
        state,
      })
      return 'https://accounts.google.com/o/oauth2/v2/auth?' + q.toString()
    }
    const q = new URLSearchParams({
      client_id: p.clientId,
      redirect_uri: p.redirectUri,
      scope: 'read:user user:email',
      allow_signup: 'true',
      state,
    })
    return 'https://github.com/login/oauth/authorize?' + q.toString()
  }

  return { cfg, loaded, $load, mediaUrl, oauthAuthURL }
})
