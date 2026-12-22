// Run with node --test scripts/test-hermes-plugin.mjs. No Desktop or network.
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import test from 'node:test'

const plugin = readFileSync(new URL('../helpers/hermes-desktop/plugin.js', import.meta.url), 'utf8')
  .replace(/^import .*$/gm, '').replace('export default {', 'const plugin = {')

function fixture() {
  const owner = {connectionId: 'remote-one', profile: 'research'}
  const values = {connectionId: owner.connectionId, gatewayProfile: owner.profile, focusedSessionOwner: owner,
    gateway: 'open', activeSessionId: 'live', busy: false, awaitingResponse: false, busyBySession: {}, model: 'test', cwd: '/work',
    focusedStoredSessionId: 'saved', focusedSessionId: 'live'}
  const events = {}, listeners = [], sent = [], submissions = [], notifications = []
  const state = Object.fromEntries(Object.keys(values).map(k => [k, {
    get: () => values[k], subscribe: fn => { listeners.push(fn); return () => {} }
  }]))
  const host = {state, onEvent: (type, fn) => { events[type] = fn },
    composer: {getDraft: async () => '', submit: (...args) => { submissions.push(args); return true }}}
  const ws = {readyState: 1, send: data => sent.push(JSON.parse(data)), close() {}}
  let dialog
  const document = {createElement: () => ({style: {}, append(...items) { this.items = items },
    showModal() {}, remove() { dialog = null }}), body: {append(node) { dialog = node }}}
  const api = Function('host','document','WebSocket','COMPOSER_AREAS','ws','ctx', plugin + `
    plugin.register(ctx)
    socket = ws
    machine = 'remote-one'
    profile = 'research'
    update({paired:true, alerts:true})
    share('Research', {owner: activeOwner(), stored:'saved'})
    return {action, publish, disconnect, writes:()=>update({writes:true}), get:()=>view}
  `)(host, document, {OPEN: 1}, {}, ws, {register(){},onDispose(){},os:{notify: n => notifications.push(n)}})
  const event = (type, seq, changes = {}) => events[type]({...owner, type, seq, session_id: 'live',
    admission_id: 'run', payload: {status:'complete',text:'private reply'}, ...changes})
  const change = patch => { Object.assign(values, patch); listeners.forEach(fn => fn()) }
  const key = api.get().chats[0].key
  const request = kind => api.action({id:crypto.randomUUID(), kind, key, text:'follow up'})
  const complete = () => {event('message.start',1);event('message.complete',2)}
  return {api, host, sent, event, change, submissions, notifications, complete, request,
    approve: () => dialog?.items.at(-1).onclick, decline: () => dialog.items.at(-2).onclick()}
}

test('remote identity, live baseline and explicit read', () => {
  const f = fixture()
  f.event('message.complete', 1)
  f.event('message.start', 2, {connectionId:'local'})
  f.event('message.start', 3, {profile:'other'})
  assert.equal(f.sent.length, 1)
  f.complete()
  assert.equal(f.notifications.length, 1)
  assert.equal(f.sent.at(-1).chats[0].progress, 'completed')
  assert.ok(!JSON.stringify(f.sent).includes('private reply'))
  f.request('read')
  assert.equal(f.sent.at(-1).reply, 'private reply')
  f.change({connectionId:'remote-two'})
  assert.equal(f.api.get().paired, false)
  assert.deepEqual(f.api.get().chats, [])
})

test('read-only, decline, revoke, disconnect, busy and changed turns cannot send', async () => {
  const readOnly = fixture()
  readOnly.complete()
  readOnly.request('send')
  assert.equal(readOnly.approve(), undefined)
  for (const end of [f => f.decline(), f => f.api.publish([]), f => f.api.disconnect(),
    f => f.change({busy:true}), f => f.change({activeSessionId:"another-primary"}), f => f.change({gatewayProfile:'other'}),
    f => f.event('message.start',3,{admission_id:'next'}), f => f.change({focusedStoredSessionId:'other'})]) {
    const f = fixture()
    f.complete()
    f.api.writes()
    f.request('send')
    const stale = f.approve()
    end(f)
    await stale({isTrusted:true})
    assert.equal(f.submissions.length, 0)
  }
})

test('one approval, no retry on lost receipt', async () => {
  const f = fixture()
  f.complete()
  f.api.writes()
  f.host.composer.submit = (...args) => { f.submissions.push(args); throw Error() }
  f.request('send')
  const click = f.approve()
  await click({isTrusted:true})
  await click({isTrusted:true})
  assert.deepEqual(f.submissions, [['live','follow up']])
  assert.equal(f.sent.at(-1).result, 'uncertain')
  f.request('send')
  assert.equal(f.approve(), undefined)
})

test('a refused dispatch preserves the reply and requires a fresh approval', async () => {
  const f = fixture()
  f.complete()
  f.api.writes()
  f.host.composer.submit = (...args) => { f.submissions.push(args); return false }
  f.request('send')
  const click = f.approve()
  await click({isTrusted:true})
  assert.equal(f.sent.at(-1).result, 'blocked')
  f.request('read')
  assert.equal(f.sent.at(-1).reply, 'private reply')
  f.request('send')
  assert.equal(f.sent.at(-1).result, 'review')
  await click({isTrusted:true})
  assert.equal(f.submissions.length, 1)
  f.decline()
})

test('remote task requires an empty primary draft and the same connected owner through approval', async () => {
  for (const change of [null, {gateway:'closed'}, {connectionId:'local'}, {activeSessionId:'other'}, {model:'other'}]) {
    const f = fixture()
    f.api.writes()
    f.change({focusedStoredSessionId:null, focusedSessionId:null})
    f.request('start')
    assert.equal(f.approve(), undefined)
    f.change({activeSessionId:null})
    f.request('start')
    const approval = f.approve()({isTrusted:true})
    if (change) f.change(change)
    await approval
    assert.deepEqual(f.submissions, change ? [] : [['new','follow up']])
  }
})

test('a turn without an admission ID invalidates the previous remote reply', () => {
  const f = fixture()
  f.complete()
  f.event('message.start',3,{admission_id:null})
  f.request('read')
  assert.equal(f.sent.at(-1).result, 'unavailable')
})

test('a replacement runtime revokes the old share and cached remote reply', async () => {
  const f = fixture()
  f.complete()
  f.change({focusedSessionId:'replacement'})
  await Promise.resolve()
  assert.deepEqual(f.api.get().chats, [])
  f.request('read')
  assert.equal(f.sent.at(-1).result, 'blocked')
})

test('returning to the same runtime preserves the share across split ID updates', async () => {
  const f = fixture()
  f.complete()
  f.change({focusedStoredSessionId:'other', focusedSessionId:'other-live'})
  f.change({focusedStoredSessionId:'saved'})
  f.change({focusedSessionId:null})
  await Promise.resolve()
  f.change({focusedSessionId:'live'})
  await Promise.resolve()
  f.request('read')
  assert.equal(f.sent.at(-1).reply, 'private reply')
})
