<script setup lang="ts">
const conf = useConfStore()
</script>

<template>
  <VApp class="fixed inset-0 h-dvh w-full overflow-hidden" :theme="conf.theme">
    <div
      class="absolute right-4 top-4 z-20 flex items-center gap-1 rounded-lg border border-on-surface/10 bg-surface/70 p-1 backdrop-blur"
    >
      <LangSwitcher />
      <AppThemeBtn />
    </div>
    <VMain class="size-full overflow-auto">
      <div class="auth-bg relative isolate flex min-h-full items-center justify-center p-4">
        <div class="auth-grid pointer-events-none absolute inset-0 -z-10" />
        <slot />
      </div>
    </VMain>
  </VApp>
</template>
