// Hermes Desktop disk plugin. Scope every action to the paired window owner.
// Only the local Desktop review dialog can approve a composer submission.
import {host, COMPOSER_AREAS} from '@hermes/plugin-sdk'
import {createElement as h, useEffect, useRef, useState, useSyncExternalStore} from 'react'

const state = host.state
const subscribers = new Set()
let view = {status: 'Disconnected', chats: []}
let socket, timeout, profile

function update(change) {
  view = {...view, ...change}
  subscribers.forEach(fn => fn())
}

function disconnect(status = 'Disconnected') {
  clearTimeout(timeout)
  cancelReview()
  turns.clear()
  const old = socket
  socket = profile = machine = undefined
  old?.close()
  update({status, chats: [], alerts: false, writes: false, paired: false, connecting: false})
}

let machine, review, notification
const turns = new Map()

// The window must already be on this machine and profile. Never dial or
// select a machine on Mercury's behalf.
function activeOwner() {
  const owner = state.focusedSessionOwner.get()
  if (!owner?.connectionId || !owner.profile || state.gateway.get() !== 'open' ||
      owner.connectionId !== state.connectionId.get() || owner.profile !== state.gatewayProfile.get()) return null
  return owner
}

function matches(owner) {
  const current = activeOwner()
  return !!current && current.profile === owner?.profile && current.connectionId === owner.connectionId
}

function pinned() {
  return matches({profile, connectionId: machine})
}

function focus() {
  return {stored: state.focusedStoredSessionId.get(), runtime: state.focusedSessionId.get(),
    model: state.model.get(), cwd: state.cwd.get()}
}

function report(id, result, reply) {
  if (socket?.readyState === WebSocket.OPEN && view.paired)
    socket.send(JSON.stringify({id, result, reply}))
}

function directory() {
  if (!view.paired || !pinned()) return
  socket.send(JSON.stringify({machine, profile, writes: !!view.writes,
    chats: view.chats.map(({key, name}) => ({key, name, progress: turns.get(key)?.status || 'unknown'}))}))
}

function observe(event) {
  if (!view.paired || !pinned() || event.profile !== profile || event.connectionId !== machine) return
  const chat = view.chats.find(item => item.runtime === event.session_id)
  if (!chat || !Number.isSafeInteger(event.seq)) return
  const previous = turns.get(chat.key)
  if (previous && event.seq <= previous.seq) return
  if (!event.admission_id) {
    if (review?.chat === chat) cancelReview('blocked')
    turns.set(chat.key, {seq: event.seq, status: 'unknown'})
    return directory()
  }
  let turn
  if (event.type === 'message.start') {
    turn = {id: event.admission_id, status: 'running'}
  } else {
    if (previous?.status !== 'running' || previous.id !== event.admission_id) return
    const payload = event.payload
    const status = {complete: 'completed', error: 'failed', interrupted: 'interrupted'}[payload?.status] || 'unknown'
    turn = {id: event.admission_id, status}
    if (status === 'completed' && !payload.partial && typeof payload.text === 'string')
      turn.text = payload.text.slice(0, 8000)
  }
  if (review?.chat === chat) cancelReview()
  turn.seq = event.seq
  turns.set(chat.key, turn)
  directory()
  if (view.alerts && ['completed', 'interrupted', 'failed'].includes(turn.status))
    notification({title: 'Hermes Desktop', body: 'A shared turn ' + turn.status + '.'})
}

function cancelReview(result = 'cancelled') {
  if (!review) return
  const pending = review
  review = null
  clearTimeout(pending.timer)
  pending.dialog.remove()
  update({status: result === 'blocked' ? 'Chat changed or draft is not empty' : 'Review ' + result})
  report(pending.id, result)
}

function eligible(pending) {
  const {chat, turn, target} = pending
  const now = focus()
  if (socket?.readyState !== WebSocket.OPEN || !view.writes || !pinned() || socket !== pending.socket || state.busy.get() ||
      state.awaitingResponse.get() || Date.now() >= pending.until ||
      Object.keys(now).some(k => now[k] !== target[k])) return false
  if (!chat) return !now.stored && !now.runtime && !state.activeSessionId.get()
  return now.runtime === state.activeSessionId.get() && !state.busyBySession.get()[chat.runtime] &&
    view.chats.includes(chat) && chat.stored === now.stored && chat.runtime === now.runtime &&
    turn?.status === 'completed' && turns.get(chat.key) === turn
}

function preview(request, chat) {
  const {id, text} = request
  if (review || !view.writes || typeof text !== 'string' || !text.trim() ||
      text.length > 2000 || /^\s*[!/]/.test(text) || /[\u0000-\u001f\u202a-\u202e\u2066-\u2069]/.test(text))
    return report(id, 'blocked')
  const target = focus()
  const dialog = document.createElement('dialog')
  const pending = {id, chat, target, socket, dialog, turn: turns.get(chat?.key), until: Date.now() + 45000}
  if (!eligible(pending)) return report(id, 'blocked')
  review = pending
  dialog.style.cssText = 'margin:auto;padding:24px;border-radius:14px;width:min(460px,90vw);color:CanvasText;background:Canvas;overflow-wrap:anywhere'
  const title = document.createElement('strong')
  title.textContent = chat ? 'Send follow-up · ' + chat.name + ' · …' + chat.stored.slice(-10) : 'Start new Hermes task'
  const details = document.createElement('p')
  details.style.whiteSpace = 'pre-wrap'
  details.textContent = [machine === 'local' ? 'Local' : 'Remote · ' + machine, 'Profile · ' + profile,
    'Directory · ' + (target.cwd || 'Desktop default'), 'Model · ' + (target.model || 'Desktop default'),
    'May contact a network provider. Desktop may queue this even after disconnect. Approval expires in 45 seconds.'].join('\n')
  const message = document.createElement('pre')
  message.style.cssText = 'white-space:pre-wrap;margin:16px 0;max-height:35vh;overflow:auto;user-select:text'
  message.textContent = text
  const cancel = document.createElement('button')
  cancel.textContent = 'Decline'
  cancel.onclick = () => cancelReview()
  dialog.oncancel = () => cancelReview()
  const send = document.createElement('button')
  send.textContent = chat ? 'Send follow-up' : 'Start task'
  send.style.cssText = 'margin-left:24px;border:1px solid;padding:6px 12px;border-radius:8px'
  send.onclick = async e => {
    if (!e.isTrusted || review !== pending || send.disabled) return
    send.disabled = true
    const address = target.runtime || 'new'
    let draft
    try { draft = await host.composer.getDraft(address) } catch { /* fail closed */ }
    if (review !== pending) return
    if (draft !== '' || !eligible(pending)) return cancelReview('blocked')
    review = null
    clearTimeout(pending.timer)
    dialog.remove()
    // Only a definite refusal leaves the reviewed turn available. A synchronous
    // Desktop event may already have replaced it with a newer turn.
    let outcome = 'uncertain'
    try {
      const dispatched = host.composer.submit(address, text)
      if (dispatched === true) outcome = 'submitted'
      if (dispatched === false) outcome = 'blocked'
    } catch {}
    if (chat && outcome !== 'blocked' && turns.get(chat.key) === pending.turn) {
      turns.delete(chat.key)
      directory()
    }
    report(id, outcome)
    update({status: outcome === 'submitted' ? 'Dispatched · delivery unconfirmed, check Desktop' : 'Check Desktop before retrying'})
  }
  dialog.append(title, details, message, cancel, send)
  document.body.append(dialog)
  pending.timer = setTimeout(() => cancelReview('expired'), 45000)
  dialog.showModal()
  report(id, 'review')
}

function action(request) {
  const {id, key, kind} = request
  if (kind === 'cancel') return cancelReview()
  if (kind === 'start') return preview(request, null)
  const chat = view.chats.find(item => item.key === key)
  if (!chat) return report(id, 'blocked')
  if (kind === 'send') return preview(request, chat)
  const turn = turns.get(key)
  if (kind === 'read' && turn?.text && !state.busyBySession.get()[chat.runtime])
    return report(id, 'reply', turn.text)
  report(id, 'unavailable')
}

function publish(chats) {
  cancelReview()
  for (const key of turns.keys()) if (!chats.some(c => c.key === key)) turns.delete(key)
  update({chats})
  directory()
}

function share(name, target) {
  const stored = target?.stored
  if (!stored || stored !== state.focusedStoredSessionId.get() || !matches(target.owner))
    return update({status: 'Chat changed. Reopen Mercury.'})
  name = name.trim().replace(/ +/g, ' ')
  if (!view.paired || !stored || !pinned()) return
  if (!/^[a-zA-Z0-9][a-zA-Z0-9 ]{0,39}$/.test(name))
    return update({status: 'Use up to 40 letters, digits and spaces.'})
  if (/\b(to|saying)\b/i.test(name)) return update({status: 'Avoid the words “to” and “saying” in chat names.'})
  const others = view.chats.filter(chat => chat.stored !== stored)
  if (others.length >= 20 || others.some(chat => chat.name.toLowerCase() === name.toLowerCase()))
    return update({status: 'Choose a unique name or remove a chat. Limit 20.'})
  const runtime = state.focusedSessionId.get()
  if (!runtime) return update({status: "Wait for Desktop to finish opening the chat."})
  publish([...others, {name, stored, runtime, key: crypto.randomUUID()}])
  update({status: 'Shared for this connection'})
}

async function proof(secret, text) {
  const bytes = new TextEncoder()
  const key = await crypto.subtle.importKey('raw', bytes.encode(secret),
    {name: 'HMAC', hash: 'SHA-256'}, false, ['sign'])
  return btoa(String.fromCharCode(...new Uint8Array(await crypto.subtle.sign('HMAC', key, bytes.encode(text)))))
}

function pair(code, owner) {
  disconnect()
  const match = /^([1-9]\d{3,4})-([A-F0-9]{32})$/.exec(code.trim().toUpperCase())
  if (!matches(owner)) return disconnect('Select the active machine and profile.')
  profile = owner.profile
  machine = owner.connectionId
  if (!profile || !match || +match[1] > 65535) return disconnect('Check the profile and pairing code.')
  update({connecting: true, status: 'Connecting…'})
  const client = crypto.randomUUID()
  let ws
  try {
    ws = socket = new WebSocket('ws://127.0.0.1:' + match[1])
  } catch {
    return disconnect('Local connection unavailable')
  }
  timeout = setTimeout(() => disconnect('Pairing timed out'), 10000)
  ws.onopen = () => { if (socket === ws) ws.send(client) }
  ws.onclose = () => { if (socket === ws) disconnect('Connection closed') }
  let phase = 'challenge'
  ws.onmessage = async event => {
    if (socket !== ws) return
    try {
      if (!pinned()) return disconnect('Machine or profile changed')
      if (phase === 'challenge') {
        phase = 'checking'
        const [nonce, signature] = event.data.split(':')
        const challenge = client + ':' + nonce
        if (signature !== await proof(match[2], 'mercury:' + challenge)) throw Error()
        const response = await proof(match[2], 'hermes:' + challenge)
        if (socket !== ws) return
        phase = 'ready'
        ws.send(response)
        return
      }
      if (phase === 'ready' && event.data === 'paired') {
        phase = 'paired'
        clearTimeout(timeout)
        update({paired: true, connecting: false, status: 'Connected to Mercury'})
        directory()
        return
      }
      if (phase !== 'paired') throw Error()
      if (event.data.startsWith("{")) return action(JSON.parse(event.data))
      const chat = view.chats.find(item => item.key === event.data)
      if (!chat || review) return
      // Only address the selected chat after verifying its owner and both IDs.
      // A null address can follow a different pane's last active composer.
      const focused = state.focusedStoredSessionId.get() === chat.stored &&
        state.focusedSessionId.get() === chat.runtime
      if (focused) host.composer.focus(chat.runtime)
      const status = focused ? 'Requested focus for ' + chat.name : 'Select ' + chat.name + ' in Desktop · …' + chat.stored.slice(-10)
      update({status})
      if (!focused) host.notify({kind: 'info', message: status})
    } catch {
      if (socket === ws) disconnect('Could not verify the connection or chat')
    }
  }
}

function subscribe(fn) {
  subscribers.add(fn)
  return () => subscribers.delete(fn)
}

function Mercury() {
  const dialog = useRef(null)
  const pairing = useRef(null)
  const {status, chats, connecting, paired} = useSyncExternalStore(subscribe, () => view)
  const [name, setName] = useState('')
  const [target, setTarget] = useState(null)
  useEffect(() => {
    if (!target) return
    const check = () => {
      if (!matches(target.owner) || target.stored !== state.focusedStoredSessionId.get())
        dialog.current?.close()
    }
    const stops = [state.focusedSessionOwner, state.focusedStoredSessionId, state.connectionId,
      state.gatewayProfile].map(atom => atom.subscribe(check))
    return () => stops.forEach(stop => stop())
  }, [target])
  const button = (text, onClick, disabled = false) =>
    h('button', {type: 'button', className: 'rounded border px-2 py-1', onClick, disabled}, text)
  return h('div', {style: {WebkitAppRegion: 'no-drag'}},
    button('Mercury', () => {
      setTarget({owner: activeOwner(), stored: state.focusedStoredSessionId.get()})
      dialog.current.showModal()
    }),
    h('dialog', {ref: dialog, onClose: () => {
      setTarget(null)
      if (pairing.current) pairing.current.value = ''
      setName('')
    }, onPaste: e => e.stopPropagation(), onKeyDown: e => {
      e.stopPropagation()
      if (e.key === 'Enter' && e.target.tagName === 'INPUT') e.preventDefault()
    }, onClick: e => e.stopPropagation(), 'aria-label': 'Mercury', className: 'm-auto rounded-xl p-5 text-sm',
      style: {background: 'Canvas', color: 'CanvasText', width: 370, whiteSpace: 'normal', overflowWrap: 'anywhere'}},
      h('div', {className: 'flex flex-col gap-3'},
        h('strong', null, 'Mercury · ' + status),
        h('p', null, target?.owner
          ? (target.owner.connectionId === 'local' ? 'Local' : 'Remote · ' + target.owner.connectionId) + ' · ' + target.owner.profile + (target.stored ? ' · Chat …' + target.stored.slice(-10) : ' · Draft')
          : 'Select a chat in the window’s active profile.'),
        h('p', null, 'Mercury can list shared chats and focus the selected composer. Live status is shared. Only explicit read requests return reply text.'),
        !paired && !connecting && h('div', null,
          h('input', {ref: pairing, type: 'password', autoComplete: 'off', placeholder: 'Mercury pairing code'}),
          button(target?.owner?.connectionId === 'local' ? 'Pair' : 'Pair remote machine', () => {
            const code = pairing.current.value
            pairing.current.value = ''
            pair(code, target?.owner)
          })),
        paired && h('div', null,
          h('input', {value: name, maxLength: 40, placeholder: 'Spoken name', onChange: e => setName(e.target.value)}),
          button('Share current chat', () => { share(name, target); setName('') }, !target?.stored || !name.trim())),
        paired && button(view.writes ? 'Disable reviewed sends' : 'Enable reviewed sends', () => {
          cancelReview()
          update({writes: !view.writes})
          directory()
        }),
        paired && button(view.alerts ? 'Mute turn notifications' : 'Notify on future turn outcomes', () => update({alerts: !view.alerts})),
        ...chats.map(chat => h('div', {key: chat.key, className: 'flex justify-between items-center'},
          chat.name, button('Remove', () => publish(view.chats.filter(item => item !== chat))))),
        (paired || connecting) && button('Disconnect', () => disconnect()),
        button('Close', () => dialog.current.close()))))
}

export default {
  id: 'mercury', name: 'Mercury',
  register(ctx) {
    ctx.register({id: 'control', area: COMPOSER_AREAS.actions, render: () => h(Mercury)})
    notification = message => ctx.os.notify(message)
    host.onEvent('message.start', observe)
    host.onEvent('message.complete', observe)
    const check = () => {
      if (review && !eligible(review)) cancelReview('blocked')
      if (socket && !pinned()) return disconnect('Machine or profile changed')
      if (!view.paired) return
      const chat = view.chats.find(item => item.stored === state.focusedStoredSessionId.get())
      if (!chat || state.focusedSessionId.get() === chat.runtime) return
      // Desktop publishes the stored ID before clearing the previous runtime.
      // Only revoke after both atoms have settled. Never delay approval checks.
      queueMicrotask(() => {
        if (!view.paired || !pinned() || !view.chats.includes(chat) ||
            state.focusedStoredSessionId.get() !== chat.stored) return
        const runtime = state.focusedSessionId.get()
        if (!runtime || runtime === chat.runtime) return
        publish(view.chats.filter(item => item !== chat))
        update({status: 'Session changed. Share this chat again.'})
      })
    }
    const stops = [state.focusedSessionOwner, state.connectionId, state.gatewayProfile, state.gateway, state.busy, state.busyBySession, state.awaitingResponse, state.activeSessionId, state.focusedSessionId, state.focusedStoredSessionId, state.cwd, state.model].map(atom => atom.subscribe(check))
    ctx.onDispose(() => { stops.forEach(stop => stop()); disconnect() })
  }
}
