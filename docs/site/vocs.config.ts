import { defineConfig } from 'vocs/config'
import manifest from './publication.json' with { type: 'json' }

export default defineConfig({
  title: 'vp',
  description: 'A credential broker for your agents, scripts and CI.',
  srcDir: '.published',
  renderStrategy: 'full-static',
  checkDeadlinks: true,
  colorScheme: 'light dark',
  sidebar: manifest.pages.map(({ title, route }) => ({ text: title, link: route })),
  llms: { generateMarkdown: true },
  accentColor: 'light-dark(oklch(0.68 0.19 48), oklch(0.76 0.17 55))',
})
