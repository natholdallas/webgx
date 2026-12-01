import { setupSdk } from '@sdk/client'
import { toast } from 'vue-sonner'

// The SDK package is framework-agnostic, so the app injects its primitives
// here. Plugins run before the global route middleware, which is what restores
// the session through `api.auth.refresh()` — so the hooks are always installed
// before the first request.
export default defineNuxtPlugin((nuxtApp) => {
  // The initial session restore runs from the router's `app:created` hook,
  // before the root component (and its <Toaster>) is mounted, and vue-sonner
  // only streams to mounted toasters without replaying history. Buffer those
  // early notifications so a failed first request still surfaces after mount.
  const pending: (() => void)[] = []
  let mounted = false
  nuxtApp.hook('app:mounted', () => {
    mounted = true
    for (const show of pending.splice(0)) show()
  })
  const notify = (show: () => void) => {
    if (mounted) show()
    else pending.push(show)
  }

  setupSdk({
    baseURL: () => useRuntimeConfig().public.apiBase,
    auth: () => useAuthStore(),
    t: (key) => useNuxtApp().$i18n.t(key) as string,
    notify: {
      success: (message) => notify(() => toast.success(message)),
      warn: (message) => notify(() => toast.warning(message)),
      error: (message) => notify(() => toast.error(message)),
    },
  })
})
