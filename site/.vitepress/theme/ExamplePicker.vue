<script setup lang="ts">
// A box of code with a menu that chooses which example it shows. Every example is in the page, so it reads without
// JavaScript too, one after the other.
import { onMounted, ref } from 'vue'

const props = defineProps<{ examples: { id: string; title: string }[] }>()
const chosen = ref(props.examples[0].id)
const ready = ref(false)
onMounted(() => (ready.value = true))
</script>

<template>
  <div class="picker">
    <div v-if="ready" class="picker-bar">
      <select v-model="chosen" aria-label="Example">
        <option v-for="{ id, title } in examples" :key="id" :value="id">{{ title }}</option>
      </select>
      <slot name="more"><a href="./examples">All examples</a></slot>
    </div>
    <div v-for="({ id }, i) in examples" v-show="ready ? id === chosen : i === 0" :key="id" class="picker-example">
      <slot :name="id" />
    </div>
  </div>
</template>
