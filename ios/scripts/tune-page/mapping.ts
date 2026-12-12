import type { ControlDescriptor, GroupPreset, State } from 'knobs'
import type { Phone } from '../tune-server'

export const title = (s: string) => s.replace(/([a-z])([A-Z])/g, '$1 $2').replace(/^./, c => c.toUpperCase())
const sectionNames: Record<string, string> = {
  launch: 'Launch Bloom',
  drawer: 'Session List',
  session: 'Session',
  transcript: 'Transcript',
  composer: 'Composer',
  modelPicker: 'Model Picker',
}

/** Stable IDs are separate from short labels: two screens can both have Spacing. */
export function mapPhone(phone: Phone, showsAll: boolean) {
  const shown = new Set(phone.schema.map(d => d.group).filter(g =>
    !phone.hidden.includes(g) && (showsAll || phone.context.groups.includes(g))))
  const sectionFor = (g: string) => sectionNames[g] ?? title(g)
  const cardOf = new Map<string, string>()
  const setFor = new Map<string, string>()
  const groupLabels: Record<string, string> = {}
  const groupPresets: Record<string, GroupPreset[]> = {}
  const cardSets = (phone.presets ?? []).filter(s => s.key.endsWith('.presets'))
  const owned = new Set(cardSets.flatMap(s => s.keys))
  for (const set of phone.presets ?? []) {
    if (!shown.has(set.group)) continue
    // New card-sized sets supersede the old screen-wide sets on newer phones.
    if (!set.key.endsWith('.presets') && set.keys.some(k => owned.has(k))) continue
    const card = set.key
    setFor.set(card, set.key)
    groupLabels[card] = set.label
    groupPresets[card] = set.presets
    for (const key of set.keys) cardOf.set(key, card)
  }
  const descriptors: ControlDescriptor[] = phone.schema.filter(d => shown.has(d.group)).map(d => {
    const parts = d.key.split('.')
    // Flat families (numbers.duration, numbers.blur…) form one card.
    const group = cardOf.get(d.key) ?? (parts.length > 2 ? parts.slice(0, 2).join('.') : d.group)
    groupLabels[group] ??= title(parts.length > 2 ? parts[1]! : d.group)
    return { ...d, section: sectionFor(d.group), group }
  })
  const presets: Record<string, State> = {}
  const feels: Record<string, string[]> = {
    Calm: ['Gentle', 'Soft'], Lively: ['Lively', 'Snappy'],
    Compact: ['Compact', 'Tight', 'Dense', 'Subtle', 'Crisp'], Showcase: ['Airy', 'Lively', 'Soft', 'Easy'],
  }
  for (const [name, preferences] of Object.entries(feels)) {
    presets[name] = {}
    for (const variants of Object.values(groupPresets)) {
      const pick = preferences.map(n => variants.find(v => v.name === n)).find(Boolean)
      if (pick) Object.assign(presets[name], pick.values)
    }
  }
  return { descriptors, groupLabels, groupPresets, presets, setFor, shown, sectionFor }
}
