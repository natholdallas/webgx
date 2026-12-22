import { watch } from 'vue'

type Mode = 'light' | 'dark'

const fallback: Record<Mode, string> = {
  light: '#171717',
  dark: '#E5E5E5',
}

function normalizeHex(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined
  const hex = value.trim().replace(/^#/, '')
  if (/^[0-9a-f]{3}$/i.test(hex)) {
    return `#${hex
      .split('')
      .map((c) => c + c)
      .join('')}`
  }
  if (/^[0-9a-f]{6}$/i.test(hex)) return `#${hex}`
  return undefined
}

function resolveColor(input: unknown, mode: Mode): string {
  if (typeof input === 'string') return normalizeHex(input) ?? fallback[mode]
  if (input && typeof input === 'object') {
    const colors = input as Partial<Record<Mode, string>>
    const primary = normalizeHex(colors.light) ?? fallback.light
    if (mode === 'light') return primary
    return normalizeHex(colors.dark) ?? primary
  }
  return fallback[mode]
}

function luminance(hex: string): number {
  const [r = 0, g = 0, b = 0] = [1, 3, 5].map((i) => {
    const value = Number.parseInt(hex.slice(i, i + 2), 16) / 255
    return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4
  })
  return 0.2126 * r + 0.7152 * g + 0.0722 * b
}

function darken(hex: string, amount = 0.2): string {
  const channels = [1, 3, 5].map((i) => {
    const value = Math.round(Number.parseInt(hex.slice(i, i + 2), 16) * (1 - amount))
    return value.toString(16).padStart(2, '0')
  })
  return `#${channels.join('')}`.toUpperCase()
}

export default defineNuxtPlugin({
  name: 'theme',
  dependsOn: ['vuetify:nuxt:client:plugin'],
  setup() {
    const appConfig = useAppConfig()
    const theme = useNuxtApp().$vuetify.theme

    function apply() {
      for (const mode of ['light', 'dark'] as const) {
        const colors = theme.themes.value[mode]?.colors
        if (!colors) continue
        const primary = resolveColor(appConfig.theme?.primary, mode)
        colors.primary = primary
        colors['primary-darken-1'] = darken(primary)
        colors['on-primary'] = luminance(primary) > 0.179 ? '#171717' : '#FAFAFA'
      }
    }

    apply()
    watch(() => appConfig.theme?.primary, apply, { deep: true })
  },
})
