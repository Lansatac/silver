import DefaultTheme from 'vitepress/theme'
import type { Theme } from 'vitepress'
import { h } from 'vue'
import ExamplePicker from './ExamplePicker.vue'
import PageStatus from './PageStatus.vue'
import './style.css'

export default {
  extends: DefaultTheme,
  Layout: () => h(DefaultTheme.Layout, null, { 'doc-before': () => h(PageStatus) }),
  enhanceApp({ app }) {
    app.component('ExamplePicker', ExamplePicker)
  },
} satisfies Theme
