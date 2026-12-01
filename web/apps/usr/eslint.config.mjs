// @ts-check
import withNuxt from './.nuxt/eslint.config.mjs'

export default withNuxt(
  {
    ignores: ['app/components/ui/**', 'src-tauri/**'],
  },
  {
    files: ['**/*.vue'],
    rules: {
      // Prettier writes `<input />` / `<br />`; keep the linter in agreement.
      'vue/html-self-closing': ['error', { html: { void: 'always' } }],
    },
  },
)
