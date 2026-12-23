<script setup lang="ts">
import { api, AuthIn } from '@sdk/client/adm'

definePageMeta({
  layout: 'minimal',
  name: 'entrance',
})

const auth = useAuthStore()
const model = ref(inst(AuthIn))

const { loading: signing, send: signIn } = useRequest(() => api.auth.signIn(model.value), {
  immediate: false,
}).onSuccess(auth.$signIn)
</script>

<template>
  <div class="w-full">
    <ComCtl class="w-full">
      <VCard border rounded="lg" class="mx-auto w-full max-w-md overflow-hidden">
        <div class="h-1 bg-gradient-to-r from-primary to-secondary" />
        <VCardText class="flex flex-col gap-6 p-6 sm:p-8">
          <div class="flex justify-center"><AppBrand /></div>

          <div class="space-y-1 text-center">
            <h1 class="text-title-large font-weight-bold">{{ $t('sign.in') }}</h1>
            <p class="text-body-medium text-medium-emphasis">{{ $t('sign.in.desc') }}</p>
          </div>

          <FormLogin v-model="model" :loading="signing" :submit-text="$t('sign.in')" @submit="signIn" />
        </VCardText>
      </VCard>
    </ComCtl>
    <VProgressLinear :active="signing" :indeterminate="signing" color="primary" class="fixed inset-x-0 top-0 z-50" />
  </div>
</template>
