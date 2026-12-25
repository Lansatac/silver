<script setup lang="ts">
// The page's status from the tables of docs/README.md, above its title.
import { computed } from 'vue'
import { useData } from 'vitepress'

const { theme, page } = useData()
const status = computed<string | undefined>(() => theme.value.status[page.value.filePath])
const proposal = computed(() => page.value.filePath.startsWith('docs/proposals/'))
// A status can link to a section, which the page itself has: its text is enough here.
const text = computed(() => status.value?.replace(/\[([^\]]+)\]\([^)]*\)/g, '$1').split(/(`[^`]+`)/) ?? [])
const kind = computed(() =>
  status.value?.startsWith('Implemented') ? 'built' : status.value?.startsWith('Partial') ? 'partial' : 'unbuilt',
)
</script>

<template>
  <p v-if="proposal" class="page-status">
    <span class="page-status-mark unbuilt" />
    <span>Proposal. This is a design, and the page says how much of it is built.</span>
  </p>
  <p v-else-if="status" class="page-status">
    <span :class="['page-status-mark', kind]" />
    <span>
      <template v-for="(part, i) in text" :key="i">
        <code v-if="part.startsWith('`')">{{ part.slice(1, -1) }}</code>
        <template v-else>{{ part }}</template>
      </template>
    </span>
  </p>
</template>
