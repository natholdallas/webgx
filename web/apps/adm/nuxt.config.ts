const seoEnabled = process.env.ENABLE_SEO === 'true' ? true : false
const sitemapRoutes = seoEnabled ? ['/sitemap.xml'] : []

// https://nuxt.com/docs/api/configuration/nuxt-config
export default defineNuxtConfig({
  ssr: false,
  compatibilityDate: '2026-05-27',

  // Declare the runtime config shape so `useRuntimeConfig().public.apiBase` is
  // typed as a string. The value itself comes from NUXT_PUBLIC_API_BASE at build
  // time (main.sh derives it from domains[]/app_env); an empty default means
  // "same origin", which is what a reverse-proxied deployment wants.
  runtimeConfig: {
    public: {
      apiBase: '',
    },
  },

  // dev
  devtools: {
    enabled: false,
  },
  devServer: {
    // ./main.sh dev allocates a per-repo port and passes it as DEV_PORT.
    port: Number(process.env.DEV_PORT) || 3001,
  },

  css: [
    // css
    '~/assets/styles/css/vuetify.css',
    '~/assets/styles/css/tailwind.css',
    '~/assets/styles/css/main.css',
    '~/assets/styles/css/fonts.css',
    '~/assets/styles/css/transition.css',
    '~/assets/styles/css/utilities.css',
    '~/assets/styles/css/admin.css',
  ],
  modules: [
    // modules
    '@natholdallas/alova',
    '@natholdallas/i18n',
    '@natholdallas/infra',
    '@natholdallas/vuetify',
    '@natholdallas/pinia',
    '@natholdallas/tauri',
  ],

  // Deep-merged over the shared module's `moduleDependencies` defaults.
  vuetify: {
    vuetifyOptions: {
      theme: {
        defaultTheme: 'system',
        utilities: true,
        themes: {
          light: {
            dark: false,
            // Neutral monochrome palette mirroring usr's shadcn tokens
            // (`web/apps/usr/app/assets/tailwind.css`): ink-on-white in light,
            // white-on-ink in dark. Semantic status hues stay to keep meaning.
            colors: {
              'background': '#FFFFFF',
              'surface': '#FFFFFF',
              'surface-bright': '#FFFFFF',
              'surface-light': '#FAFAFA',
              'surface-variant': '#F5F5F5',
              'on-surface': '#0A0A0A',
              'on-surface-variant': '#737373',
              'on-background': '#0A0A0A',
              'primary': '#171717',
              'primary-darken-1': '#0A0A0A',
              'on-primary': '#FAFAFA',
              'secondary': '#737373',
              'secondary-darken-1': '#525252',
              'on-secondary': '#FAFAFA',
              'accent': '#525252',
              'error': '#E7000B',
              'on-error': '#FAFAFA',
              'info': '#0284C7',
              'on-info': '#FAFAFA',
              'success': '#059669',
              'on-success': '#FAFAFA',
              'warning': '#D97706',
              'on-warning': '#FAFAFA',
            },
          },
          dark: {
            dark: true,
            colors: {
              'background': '#0A0A0A',
              'surface': '#0D0D0D',
              'surface-bright': '#171717',
              'surface-light': '#171717',
              'surface-variant': '#262626',
              'on-surface': '#FAFAFA',
              'on-surface-variant': '#A3A3A3',
              'on-background': '#FAFAFA',
              'primary': '#E5E5E5',
              'primary-darken-1': '#D4D4D4',
              'on-primary': '#171717',
              'secondary': '#A3A3A3',
              'secondary-darken-1': '#737373',
              'on-secondary': '#171717',
              'accent': '#A3A3A3',
              'error': '#FF6467',
              'on-error': '#171717',
              'info': '#38BDF8',
              'on-info': '#171717',
              'success': '#34D399',
              'on-success': '#171717',
              'warning': '#FBBF24',
              'on-warning': '#171717',
            },
          },
        },
      },
    },
  },

  app: {
    rootAttrs: { id: 'root' },
    head: {
      // CSS layer order is fixed by the first `@layer` statement in document
      // order, and Vuetify emits its own statements first. This critical inline
      // style is rendered before any stylesheet, so preflight (tailwind-reset)
      // loses to Vuetify component rules and Tailwind utilities win after.
      style: [
        {
          tagPriority: 'critical',
          innerHTML:
            '@layer tailwind-theme, tailwind-reset, vuetify-core, vuetify-components, vuetify-overrides, vuetify-utilities, tailwind-utilities, vuetify-final;',
        },
      ],
      meta: [
        {
          name: 'viewport',
          content: 'width=device-width, initial-scale=1',
        },
      ],
    },
  },

  i18n: {
    strategy: 'no_prefix',
    locales: [
      {
        code: 'en-US',
        language: 'en-US',
        name: 'English',
        file: { path: 'en_us.ts', cache: true },
      },
      {
        code: 'zh-CN',
        language: 'zh-CN',
        name: 'Chinese',
        file: { path: 'zh_cn.ts', cache: true },
      },
      {
        code: 'zh-TW',
        language: 'zh-TW',
        name: 'Traditional Chinese',
        file: { path: 'zh_tw.ts', cache: true },
      },
      {
        code: 'ja-JP',
        language: 'ja-JP',
        name: 'Japanese',
        file: { path: 'ja_jp.ts', cache: true },
      },
    ],
    defaultLocale: 'en-US',
    skipSettingLocaleOnNavigate: false,
    autoDeclare: true,
    langDir: 'locale',
    restructureDir: 'app',
    experimental: {
      typedOptionsAndMessages: 'default',
    },
    detectBrowserLanguage: {
      useCookie: true,
      fallbackLocale: 'en-US',
    },
  },

  site: {
    // Absolute origin for canonical URLs, sitemap entries and OG images. main.sh
    // derives NUXT_PUBLIC_SITE_URL from domain_<app> at build time; without it
    // the SEO output has no absolute URLs.
    url: process.env.NUXT_PUBLIC_SITE_URL ?? '',
    indexable: seoEnabled,
  },

  seo: {
    enabled: seoEnabled,
    meta: {
      description: '',
    },
  },

  sitemap: {
    enabled: seoEnabled,
  },

  schemaOrg: {
    enabled: seoEnabled,
  },

  // Vuetify emits a single entry chunk measuring 557 kB, past Vite's default
  // 500 kB warning threshold. For a statically hosted SPA admin shell that
  // limit only produces noise, so raise it rather than chase 57 kB with a
  // vendor-splitting config.
  vite: {
    build: {
      chunkSizeWarningLimit: 800,
    },
  },

  nitro: {
    compressPublicAssets: true,
    output: {
      dir: 'dist',
      publicDir: 'dist/public',
      serverDir: 'dist/server',
    },
    prerender: {
      routes: [...sitemapRoutes],
    },
  },

  postcss: {
    plugins: {
      // cssnano's postcss-calc cannot parse the relative-colour / calc syntax
      // Tailwind emits and logs `Lexical error` warnings. Keep every other
      // cssnano transform; skip only the calc rewrite.
      cssnano: { preset: ['default', { calc: false }] },
    },
  },
})
