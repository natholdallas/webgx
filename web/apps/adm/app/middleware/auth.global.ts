export default defineNuxtRouteMiddleware(async (to) => {
  const auth = useAuthStore()
  // Pages that must stay reachable without a session: only the sign-in screen.
  // The admin app has no social login and no OAuth callback page.
  const publicPages = ['entrance']
  if (auth.accessToken) return to.name === 'entrance' ? navigateTo({ name: 'index' }) : undefined
  if (publicPages.includes(String(to.name))) return
  if (await auth.$restore()) return
  return navigateTo({ name: 'entrance' })
})
