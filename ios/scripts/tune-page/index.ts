import { createRemoteControls, type RemoteControls } from 'knobs'
import { mountPage, type Page, type PageCard } from 'knobs/panel'
import type { MotionJump, Phone, PlaygroundStatus } from '../tune-server'
import { mapPhone, title } from './mapping'

type Choices = [string, string][]
type Command = { action: string; value?: string; key?: string; flag?: boolean; number?: number }
type Options = {
  host: HTMLElement
  elements: Record<string, HTMLElement>
  send(message: object): void
  inspect(jump: MotionJump): void
  included(id: string): boolean
  toggleIncluded(id: string): void
  clearJumps(): void
  transcriptPresets: Choices
  transcriptReplays: Choices
  drawerPresets: Choices
  drawerShortcuts: Choices
  drawerSections: Choices
  composerCategories: Record<string, Choices>
}

export function createTuneUI(options: Options) {
  let remote: RemoteControls | undefined
  let page: Page | undefined
  let schemaKey = ''
  let valuesKey = ''
  let playgroundKey = ''
  let showsAll = true
  let latest: Phone | undefined
  let updatePlayground: (s: PlaygroundStatus) => void = () => {}
  let updateWatch: (p: Phone) => void = () => {}
  let updateGroups: () => void = () => {}
  let playerCard: PageCard | undefined
  const send = options.send
  const change = (message: object) => {
    // A quick round trip can return to the last snapshot. It still acknowledges
    // the local edit and must release the remote controls' echo holds.
    valuesKey = ''
    send(message)
  }
  const command = (c: Command) => send({ type: 'playgroundCommand', command: c })

  let activeLoopAction: string | null = null

  function formatBakeSnippet(prefixes: string[]): string {
    if (!latest) return '# Connect simulator/phone first'
    const matching = latest.schema.filter(d => prefixes.some(p => d.key.startsWith(p)))
    const changed = matching.filter(d => d.key in (latest?.values ?? {}) && latest!.values[d.key] !== d.default)
    const lines = [`# OpenCode iOS (${latest.app || 'playground'}) — paste into a file and run: bun scripts/tune.ts bake <file>`]
    if (changed.length > 0) {
      for (const d of changed) lines.push(`${d.key} = ${latest.values[d.key]}`)
    } else {
      lines.push('# (All knobs in this moment are currently at Native today defaults)')
      for (const d of matching) lines.push(`${d.key} = ${d.default}`)
    }
    return lines.join('\n')
  }

  function momentsCards(p: Page) {
    const specs = [
      {
        id: 'pickersPhotos',
        title: 'Pickers · + → Photos',
        primaryAction: 'plusPhotos',
        replays: [
          ['plusPhotos', '▶ + → Photos → Add'],
          ['plusMenu', '▶ + Menu'],
        ] as Choices,
        prefixes: ['pickers.', 'composer.morph.photo', 'composer.plusMenu.', 'composer.flight.'],
        presetSetKey: 'pickers.presets',
      },
      {
        id: 'pickersModel',
        title: 'Pickers · Model Sheet',
        primaryAction: 'modelSheet',
        replays: [
          ['modelSheet', '▶ Chip → Sheet → Level → Pick'],
          ['picker', '▶ Custom Picker (WIP)'],
        ] as Choices,
        prefixes: ['pickers.'],
        presetSetKey: 'pickers.presets',
      },
      {
        id: 'launchBloom',
        title: '1 · Launch Bloom (Inhale → Exhale Aperture)',
        primaryAction: 'launchBloom',
        replays: [['launchBloom', '▶ Replay Launch Bloom']] as Choices,
        prefixes: ['launch.'],
        presetSetKey: 'launch.presets',
      },
      {
        id: 'plusMenu',
        title: '2 · Plus Menu & Photos Morph',
        primaryAction: 'plusPhotos',
        replays: [
          ['plusMenu', '▶ Replay + Menu'],
          ['plusPhotos', '▶ Replay Photos Morph'],
        ] as Choices,
        prefixes: ['composer.plusMenu.', 'composer.morph.'],
      },
      {
        id: 'picker',
        title: '3 · Model Picker & Effort Scrubber',
        primaryAction: 'picker',
        replays: [
          ['picker', '▶ Replay Model Picker'],
          ['level', '▶ Replay Effort Scrubber'],
        ] as Choices,
        prefixes: ['composer.morph.', 'modelPicker.', 'composer.level.'],
      },
      {
        id: 'drawer',
        title: '4 · Drawer Open & Close (Card Spring & Depth)',
        primaryAction: 'drawer',
        replays: [['drawer', '▶ Replay Drawer Open / Close']] as Choices,
        prefixes: ['drawer.card.', 'drawer.depth.', 'drawer.dim.'],
      },
      {
        id: 'send',
        title: '5 · Composer Send Flight & Arrival',
        primaryAction: 'send',
        replays: [['send', '▶ Replay Send Flight']] as Choices,
        prefixes: ['transcript.send.', 'transcript.arrivals.', 'transcript.follow.'],
      },
    ]

    const updates: ((s: PlaygroundStatus) => void)[] = []
    for (const spec of specs) {
      const card = p.card({ title: spec.title, section: 'Playground' })
      const countBadge = document.createElement('span')
      countBadge.className = 'dim'
      card.accessory.append(countBadge)

      const speedChoice = card.choice({
        label: 'Speed (render-time)',
        options: [1, 0.5, 0.25].map(n => ({ value: String(n), label: `${n}×` })),
        value: String(latest?.playgroundStatus?.timeScale ?? 1),
        display: 'segmented',
        onChange: value => send({ type: 'slowmo', scale: Number(value) }),
      })

      const loopToggle = card.toggle({
        label: 'Loop',
        value: activeLoopAction === spec.primaryAction,
        onChange: flag => {
          activeLoopAction = flag ? spec.primaryAction : null
          command({ action: 'loop', value: spec.primaryAction, flag })
          if (latest) for (const u of updates) u(latest.playgroundStatus ?? {})
        },
      })

      const bakePre = document.createElement('pre')
      bakePre.hidden = true
      bakePre.style.marginTop = '8px'

      const resetMoment = () => {
        if (!latest) return
        const keys = latest.schema.filter(d => spec.prefixes.some(pr => d.key.startsWith(pr))).map(d => d.key)
        if (keys.length) {
          change({ type: 'setValues', values: Object.fromEntries(keys.map(k => [k, null])) })
        }
        if (spec.presetSetKey) {
          change({ type: 'preset', key: spec.presetSetKey, index: 0 })
        }
      }

      card.actions([
        ...spec.replays.map(([action, label]) => ({
          label,
          run: () => command({ action: 'replay', value: action }),
        })),
        {
          label: 'Native today (Reset)',
          run: resetMoment,
        },
        {
          label: 'Export / Bake',
          run: () => {
            const text = formatBakeSnippet(spec.prefixes)
            bakePre.textContent = text
            bakePre.hidden = false
            card.show(bakePre, true)
            navigator.clipboard?.writeText(text).catch(() => {})
          },
        },
      ])
      card.body.append(bakePre)

      updates.push(s => {
        const scale = s.timeScale ?? 1
        speedChoice.set(String([1, 0.5, 0.25].includes(scale) ? scale : 1))
        loopToggle.set(activeLoopAction === spec.primaryAction)
        if (latest) {
          const matching = latest.schema.filter(d => spec.prefixes.some(pr => d.key.startsWith(pr)))
          const changedCount = matching.filter(d => d.key in (latest?.values ?? {})).length
          countBadge.textContent = changedCount > 0 ? `${changedCount} tuned · ${matching.length} knobs` : `${matching.length} knobs`
          if (!bakePre.hidden) bakePre.textContent = formatBakeSnippet(spec.prefixes)
        }
      })
    }

    return (s: PlaygroundStatus) => {
      for (const u of updates) u(s)
    }
  }
  function playgroundCards(p: Page) {
    const updateMoments = momentsCards(p)
    const pg = p.card({ title: 'Playground & Slow Motion', section: 'Playground', collapsed: true })
    const updates: ((s: PlaygroundStatus) => void)[] = []
    const rows: { element: HTMLElement; visible(s: PlaygroundStatus): boolean; shown?: boolean }[] = []
    const visible = (element: HTMLElement, test: (s: PlaygroundStatus) => boolean) => rows.push({ element, visible: test })
    const choice = (label: string, choices: Choices, value: (s: PlaygroundStatus) => string, onChange: (v: string) => void) => {
      const initial = value(latest?.playgroundStatus ?? {})
      const control = pg.choice({
        label: label || undefined, options: choices.map(([value, label]) => ({ value, label })), value: initial, onChange,
        display: ['Slow Motion', 'Event Speed'].includes(label) ? 'segmented' : undefined,
      })
      updates.push(s => control.set(value(s)))
      return control
    }
    const toggle = (label: string, value: (s: PlaygroundStatus) => boolean, onChange: (v: boolean) => void) => {
      const control = pg.toggle({ label, value: value(latest?.playgroundStatus ?? {}), onChange })
      updates.push(s => control.set(value(s)))
      return control
    }
    choice('Playground', [['transcript', 'Transcript'], ['sessionList', 'Sessions'], ['composer', 'Composer'], ['off', 'Off']],
      s => s.active ?? 'off', value => send({ type: 'playground', playground: value === 'off' ? null : value }))
    choice('Slow Motion', [1, .5, .25, .1].map(n => [String(n), `${n}×`]),
      s => String(s.timeScale ?? 1), value => send({ type: 'slowmo', scale: Number(value) }))
    toggle('Hide Phone Tuning Panel', s => !!s.controlsOnMac, flag => command({ action: 'controlsOnMac', flag }))
    const eventSpeed = choice('Event Speed', [.25, .5, 1, 2].map(n => [String(n), `${n}×`]),
      s => String(s.eventSpeed ?? 1), value => command({ action: 'eventSpeed', number: Number(value) }))
    visible(eventSpeed.element, s => !!s.active)
    const scene = choice('Transcript Scene', options.transcriptPresets, s => s.transcriptPreset ?? 'allRows', value => command({ action: 'transcriptPreset', value }))
    visible(scene.element, s => s.active === 'transcript')
    const drawer = choice('Session List Scene', options.drawerPresets, s => s.drawer?.preset ?? 'richMix', value => command({ action: 'drawerPreset', value }))
    visible(drawer.element, s => s.active === 'sessionList')
    const shortcuts = choice('Shortcuts', options.drawerShortcuts, s => s.drawer?.shortcuts ?? 'both', value => command({ action: 'drawerToggle', key: 'shortcuts', value }))
    const sections = choice('Sections', options.drawerSections, s => s.drawer?.sections ?? 'both', value => command({ action: 'drawerToggle', key: 'sections', value }))
    for (const control of [shortcuts, sections]) visible(control.element, s => s.active === 'sessionList')
    for (const [key, label, fallback] of [
      ['longTitles', 'Long Titles', false], ['includesMuted', 'Muted Rows', true],
      ['showsDeletionError', 'Delete Error', false],
    ] as const) {
      const control = toggle(label, s => s.drawer?.[key] ?? fallback, flag => command({ action: 'drawerToggle', key, flag }))
      visible(control.element, s => s.active === 'sessionList')
    }
    const category = choice('Composer Category', Object.keys(options.composerCategories).map(k => [k, k]),
      s => s.composerCategory ?? 'Composer', value => command({ action: 'composerCategory', value }))
    visible(category.element, s => s.active === 'composer')
    for (const [category, states] of Object.entries(options.composerCategories)) {
      const regular = states.filter(([id]) => !['levelPickerBars', 'levelPickerPill'].includes(id))
      const control = choice(`${category} State`, regular, s => s.composerState ?? 'empty', value => command({ action: 'composerState', value }))
      visible(control.element, s => s.active === 'composer' && (s.composerCategory ?? 'Composer') === category)
    }
    const replays = pg.actions([])
    const appearance = choice('Appearance', [['system', 'Auto'], ['dark', 'Dark'], ['light', 'Light']], s => s.appearance ?? 'system',
      value => command({ action: 'environment', key: 'appearance', value }))
    const textSize = choice('Text Size', [['standard', '100%'], ['xxl', 'XXL'], ['ax2', 'AX2']], s => s.textSize ?? 'standard',
      value => command({ action: 'environment', key: 'textSize', value }))
    const reduceMotion = toggle('Reduce Motion', s => !!s.reduceMotion, flag => command({ action: 'environment', key: 'reduceMotion', flag }))
    for (const c of [appearance, textSize, reduceMotion]) visible(c.element, s => !!s.active)
    let actionKey = ''
    return (s: PlaygroundStatus) => {
      updateMoments(s)
      for (const update of updates) update(s)
      for (const row of rows) {
        const shown = row.visible(s)
        if (row.shown === undefined) row.element.hidden = !shown
        else if (row.shown !== shown) pg.show(row.element, shown)
        row.shown = shown
      }
      const key = JSON.stringify([s.active, s.usesNewModelPicker])
      if (key !== actionKey) {
        actionKey = key
        const actions = s.active === 'transcript' ? options.transcriptReplays : s.active === 'composer'
          ? [['call', 'Play Call'], ['floatingCall', 'Start Floating Call'], ['floatIdle', 'Call: Idle'], ['floatListening', 'Call: You Speaking'], ['floatAgent', 'Call: Agent Speaking'], ['floatBoth', 'Call: Both Speaking'], ['floatTool', 'Call: Tool Running'], ['floatRequest', 'Call: Request Waiting'], ['floatLive', 'Call: Live Audio'], ['floatExpand', 'Call: Expand & Collapse'], ['dictation', 'Play Dictation'], ['picker', 'Open Picker'], ['level', 'Pick Level']] : []
        replays.set([
          ...actions.map(([value, label]) => ({
            label: label!, disabled: value === 'title' ? !latest?.schema.some(d => d.key === 'session.title.loadingStyle')
              : ['picker', 'level'].includes(value!) && (!s.usesNewModelPicker || !latest?.schema.some(d => d.group === 'modelPicker')),
            run: () => command({ action: 'replay', value }),
          })),
          ...(s.active === 'composer' && s.usesNewModelPicker ? [['levelPickerBars', 'Level (Bars)'], ['levelPickerPill', 'Level (Pill)']].map(([value, label]) => ({
            label: label!, run: () => command({ action: 'composerState', value }),
          })) : []),
        ])
      }
    }
  }

  function watchCard(p: Page) {
    const card = p.card({ title: 'Motion Watch', section: 'Review' })
    const count = document.createElement('span')
    card.accessory.append(count)
    const list = card.list()
    const actions = card.actions([])
    const detail = document.createElement('p')
    detail.className = 'tune-jump-detail'
    card.body.append(detail)
    let selected: string | undefined
    let last = ''
    let detailShown = false
    detail.hidden = true
    const update = (phone: Phone) => {
      count.textContent = `${phone.jumps.length} jumps · ${phone.playgroundStatus?.frameCount ?? 0} frames`
      const jumps = [...phone.jumps].reverse()
      if (!jumps.some(j => j.id === selected)) selected = jumps[0]?.id
      const key = JSON.stringify([jumps, selected, jumps.map(j => options.included(j.id))])
      if (key === last) return
      last = key
      list.set(jumps.length ? jumps.map(j => ({
        key: j.id, label: `${title(j.kind)} · f${j.frame}${j.id === selected ? ' · Selected' : ''}`,
        detail: `${options.included(j.id) ? 'Included' : 'Excluded'} · ${j.magnitudePt?.toFixed(1) ?? '?'} pt · ${j.rowKinds.join(', ')}`,
        onSelect: () => { selected = j.id; update(latest!) },
      })) : [{ key: 'none', label: 'No jumps', detail: 'Run a replay or scenario to capture motion' }])
      const jump = jumps.find(j => j.id === selected)
      actions.set(jump ? [
        { label: 'Inspect', run: () => options.inspect(jump) },
        ...(jump.replayContext ? [{ label: 'Replay That', run: () => command({ action: 'replay', value: jump.replayContext!.action, key: jump.replayContext!.preset }) }] : []),
        { label: options.included(jump.id) ? 'Exclude from Report' : 'Include in Report', run: () => { options.toggleIncluded(jump.id); update(latest!) } },
        { label: 'Clear', run: options.clearJumps },
      ] : [])
      detail.textContent = jump ? `${jump.rows.join(', ')}\n${jump.runningMotions?.join(' + ') ?? ''}\n${jump.detail}` : ''
      if (detailShown !== !!jump) { detailShown = !!jump; card.show(detail, detailShown) }
    }
    return update
  }

  function sync(phone?: Phone) {
    latest = phone
    // Context and live values don't rebuild the page: its cards retain their
    // controls, focus, and in-flight height/reflow animation.
    const key = JSON.stringify(phone ? [phone.id, phone.device, phone.app, phone.schema, phone.presets] : null)
    if (!page || key !== schemaKey) {
      schemaKey = key
      valuesKey = ''
      playgroundKey = ''
      for (const element of Object.values(options.elements)) document.getElementById('legacyHosts')!.append(element)
      page?.dispose()
      const mapping = phone ? mapPhone({ ...phone, hidden: [] }, true) : undefined
      const descriptors = mapping?.descriptors ?? []
      remote = createRemoteControls('iphone-tune', phone ? mapPhone(phone, showsAll).descriptors : [], {
        // Older phone builds still acknowledge global feels key by key; release
        // each hold when its echo arrives without accepting a partial rollback.
        echo: 5000,
        values: phone?.values ?? {}, groupPresets: mapping?.groupPresets, presets: mapping?.presets,
        groupLabels: mapping?.groupLabels, defaultLabel: 'Native', groupPresetDisplay: 'auto', storage: null,
        onSet: (key, value) => change({ type: 'set', key, value }),
        onSetBatch: changes => change({ type: 'setValues', values: Object.fromEntries(changes.map(({ key, value }) => [key, value])) }),
        onReset: ({ key, group }) => {
          if (key) return
          if (!group) return change({ type: 'resetAll' })
          change({ type: 'setValues', values: Object.fromEntries(descriptors.filter(d => d.group === group).map(d => [d.key, null])) })
        },
        onPreset: ({ group, index }) => {
          const key = mapping?.setFor.get(group)
          if (key) change({ type: 'preset', key, index })
        },
      })
      const controls = remote
      page = mountPage(controls, options.host, {
        title: 'Motion Playground', theme: 'auto', columnWidth: 320, haptics: false,
        sections: ['Playground', 'Launch Bloom', 'Composer', 'Model Picker', 'Session List', 'Transcript', 'Session', 'Catch Up', 'Numbers', 'Connection', 'Review'],
        copy: () => controls.swift() || '// Nothing changed',
      })
      const p = page
      const slot = (id: string, title: string, section: string, collapsed?: boolean) => p.card({ title, section, element: options.elements[id], collapsed })
      if (!phone) {
        slot('pairCard', 'Pair an iPhone', 'Connection')
        updateGroups = () => {}
      } else {
        const context = p.card({ title: 'Phone', section: 'Connection', collapsed: true, summary: 'Connected' })
        const current = context.list()
        const all = context.toggle({ label: 'Only On-Screen Controls', value: !showsAll, onChange: value => { showsAll = !value; sync(latest) } })
        const restore = context.actions([])
        context.body.append(options.elements.aside!)
        let contextKey = ''
        updateGroups = () => {
          all.set(!showsAll)
          const s = latest!
          const key = JSON.stringify([s.context, s.hidden, s.canUndo, showsAll])
          if (key !== contextKey) {
            contextKey = key
            controls.update(mapPhone(s, showsAll).descriptors, s.values)
            context.summary(s.context.label ?? title(s.context.id))
            p.highlight({ sections: s.context.groups.map(mapping!.sectionFor) })
            current.set([{ key: 'screen', label: s.context.label ?? title(s.context.id), detail: 'On screen' }])
            restore.set([
              { label: 'Show Phone Panel', run: () => send({ type: 'panel', shown: true }) },
              ...s.canUndo.map(group => ({ label: `Undo ${title(group)} Roll`, run: () => send({ type: 'undoRoll', group }) })),
              ...s.hidden.map(group => ({ label: `Show ${title(group)}`, run: () => send({ type: 'hide', group, hidden: false }) })),
            ])
          }
        }
        updatePlayground = playgroundCards(p)
        updateWatch = watchCard(p)
        slot('jumpsCard', 'Send Report', 'Review', true)
      }
      slot('scenariosCard', 'Seeded Scenarios & Captures', 'Review', true)
      playerCard = slot('playerCard', 'Review Player', 'Review', true)
      options.elements.playerCard!.tabIndex = 0
    }
    if (phone) {
      const values = JSON.stringify(phone.values)
      if (values !== valuesKey) {
        valuesKey = values
        remote!.sync(phone.values, { replace: true })
      }
      const playground = JSON.stringify(phone.playgroundStatus ?? {})
      if (playground !== playgroundKey) {
        playgroundKey = playground
        updatePlayground(phone.playgroundStatus ?? {})
      }
      updateWatch(phone)
      updateGroups()
    }
  }
  return { sync, showPlayer: () => playerCard?.collapse(false) }
}
