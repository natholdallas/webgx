<script setup lang="ts">
import { Loader2 } from '@lucide/vue'
import { api, GitHubAuthIn, GoogleAuthIn } from '@sdk/client/usr'

definePageMeta({
  name: 'oauth-provider',
  layout: 'minimal',
})

const auth = useAuthStore()
const route = useRoute()
const loading = ref(true)
const msg = ref('')
let redirect: number | undefined

onMounted(async () => {
  const provider = String(route.params.provider ?? '')
  if (provider !== 'google' && provider !== 'github') {
    msg.value = 'oauth.failed'
    loading.value = false
    return
  }
  const code = String(route.query.code ?? '')
  const [mode, nonce] = String(route.query.state ?? '').split(':')
  if (mode !== 'login' && mode !== 'bind') {
    msg.value = 'oauth.failed'
    loading.value = false
    return
  }
  const key = `oauth:${provider}:${mode}`
  const expected = sessionStorage.getItem(key)
  // Reject callbacks whose nonce does not match the one this tab generated.
  if (!code || !nonce || expected !== nonce) {
    msg.value = 'oauth.failed'
    loading.value = false
    return
  }
  sessionStorage.removeItem(key)
  try {
    // Returning from the provider reloads the app, so the in-memory access
    // token is gone; restore it from the refresh cookie before choosing the
    // branch.
    await auth.$restore()
    if (mode === 'bind') {
      // A bind callback without a session must fail: falling through to the
      // sign-in branch would silently sign in instead of binding.
      if (!auth.accessToken) {
        msg.value = 'oauth.failed'
        loading.value = false
        return
      }
      if (provider === 'google') await api.profile.bindGoogle(inst(GoogleAuthIn, { code }))
      else await api.profile.bindGitHub(inst(GitHubAuthIn, { code }))
      await useUserStore().$load(true)
      msg.value = 'oauth.bound'
      redirect = window.setTimeout(() => navigateTo({ name: 'settings' }), 1000)
    } else if (provider === 'google') {
      auth.$signIn({ data: await api.auth.signInGoogle(inst(GoogleAuthIn, { code })) })
    } else {
      auth.$signIn({ data: await api.auth.signInGitHub(inst(GitHubAuthIn, { code })) })
    }
  } catch {
    msg.value = 'oauth.failed'
  }
  loading.value = false
})

onUnmounted(() => {
  clearTimeout(redirect)
})
</script>

<template>
  <ComCtl class="flex items-center justify-center p-4">
    <UiCard class="w-full max-w-112.5 gap-4 p-6 text-center">
      <UiButton class="pointer-events-none" :class="{ hidden: !loading }" variant="ghost" disabled>
        <Loader2 class="size-4 animate-spin" />
      </UiButton>
      <template v-if="!loading">
        <p class="text-muted-foreground">{{ msg ? $t(msg) : '' }}</p>
        <UiButton v-if="msg === 'oauth.failed'" variant="outline" @click="navigateTo({ name: 'entrance' })">
          {{ $t('sign.in') }}
        </UiButton>
      </template>
    </UiCard>
  </ComCtl>
</template>
