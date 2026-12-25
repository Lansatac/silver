---
layout: home
title: The Silver programming language
titleTemplate: false
---

<div class="front">
<div class="front-text">

# Silver

<!-- readme-introduction: text -->

<div class="front-actions">
<a class="front-button" href="./start">Get started</a>
<a class="front-button front-button-plain" href="https://github.com/Lansatac/silver/releases/latest">Download</a>
</div>

For Linux and Windows on x64. Silver is young, and the language may still change: see [the status](#status).

</div>

<ExamplePicker :examples="[
  { id: 'shapes', title: 'Parse, match and add up' },
  { id: 'words', title: 'Count the words of a text' },
  { id: 'orders', title: 'Read JSON into your own types' },
  { id: 'html', title: 'Write an interface' },
  { id: 'fibonacci', title: 'Make a range that never ends' },
  { id: 'life', title: 'Play the Game of Life' },
]">
<template #shapes>

<!-- readme-introduction: program -->

</template>
<template #words>

<!-- program: examples/words.ag -->

</template>
<template #orders>

<!-- program: examples/orders.ag -->

</template>
<template #html>

<!-- program: examples/html.ag -->

</template>
<template #fibonacci>

<!-- program: examples/fibonacci.ag -->

</template>
<template #life>

<!-- program: examples/life.ag -->

</template>
</ExamplePicker>
</div>

## What Silver is like

<!-- readme: What Silver is like -->

## Find your way {.front-map-heading}

<div class="front-map">
<div>

### Learn

[Get started](./start.md) with a download and a first program, then read through the [examples](./examples.md).

</div>
<div>

### The language

The reference has a page for each area, from [syntax](/docs/language/syntax.md) and [types](/docs/language/types.md) to [interfaces](/docs/language/interfaces.md) and [modules](/docs/language/modules.md).

</div>
<div>

### The library

The [standard library](/docs/index.md#standard-library) covers [strings](/docs/stdlib/string.md), [ranges](/docs/stdlib/range.md), [JSON](/docs/stdlib/json.md), [dates and times](/docs/stdlib/time.md) and more.

</div>
<div>

### The tool

[`silver`](/docs/silver.md) runs, builds and tests programs, and manages projects and their packages.

</div>
<div>

### What's next

The [proposals](/docs/proposals/attributes.md) are designs for the language. Each one starts by saying what's decided and what's built.

</div>
<div>

### Take part

The source is [on GitHub](https://github.com/Lansatac/silver), and so is the place to [report a problem](https://github.com/Lansatac/silver/issues).

</div>
</div>

## Status

<!-- readme: Status -->
