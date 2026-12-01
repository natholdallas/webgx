// @ts-check
import withNuxt from './.nuxt/eslint.config.mjs'

export default withNuxt(
  {
    ignores: ['src-tauri/**'],
  },
  {
    files: ['**/*.vue'],
    rules: {
      // Vuetify uses dotted slot names (`#item.data-table-expand`) which
      // eslint-plugin-vue misreads as modifiers.
      'vue/valid-v-slot': 'off',
      // Prettier writes `<input />` / `<br />`; keep the linter in agreement.
      'vue/html-self-closing': ['error', { html: { void: 'always' } }],
    },
  },
)
