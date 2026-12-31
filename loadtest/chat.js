// Chat load test: many people in many servers, each with an open WebSocket, sending messages.
// Measures the send request (REST) and the end-to-end delivery to the other members' sockets.
// Run with loadtest/run.sh (see loadtest/README.md).
import http from 'k6/http'
import ws from 'k6/ws'
import { check } from 'k6'
import { Counter, Trend } from 'k6/metrics'

const BASE = __ENV.BASE_URL || 'http://localhost:3000'
const ORIGIN = __ENV.ORIGIN || 'http://localhost:3000'
const USERS = Number(__ENV.USERS || 200)
const ROOM_SIZE = Number(__ENV.ROOM_SIZE || 10)
const SEND_INTERVAL_S = Number(__ENV.SEND_INTERVAL || 2)
const DURATION_S = Number(__ENV.DURATION || 180)
const RUN = __ENV.RUN_ID || `${Date.now()}`

const delivery = new Trend('message_delivery_ms', true)
const delivered = new Counter('messages_delivered')
const sent = new Counter('messages_sent')

export const options = {
  setupTimeout: '10m',
  scenarios: {
    chat: { executor: 'per-vu-iterations', vus: USERS, iterations: 1, maxDuration: `${DURATION_S + 60}s` },
  },
  thresholds: {
    'http_req_duration{name:send}': ['p(95)<300'],
    message_delivery_ms: ['p(95)<500'],
    'checks{check:sent}': ['rate>0.99'],
  },
  summaryTrendStats: ['avg', 'p(50)', 'p(95)', 'p(99)', 'max'],
}

function cookie(jar, name) {
  const values = jar.cookiesForURL(BASE)[name]
  return values && values.length ? values[0] : ''
}

/** Signs up one person and returns what their virtual user needs: session, CSRF token, ids. */
function signUp(index) {
  const jar = new http.CookieJar()
  http.get(`${BASE}/api/v1/auth/csrf`, { jar })
  const response = http.post(`${BASE}/api/v1/auth/register`, JSON.stringify({
    email: `lt-${RUN}-${index}@load.test`, displayName: `Load ${index}`, password: 'load-test-password',
  }), { jar, headers: { 'Content-Type': 'application/json', 'X-XSRF-TOKEN': cookie(jar, 'XSRF-TOKEN') } })
  if (response.status !== 201) throw new Error(`register ${index}: ${response.status} ${response.body}`)
  // The CSRF token rotates on sign-in.
  http.get(`${BASE}/api/v1/auth/csrf`, { jar })
  return { jar, userId: response.json('id') }
}

function headers(user) {
  return {
    'Content-Type': 'application/json',
    Cookie: `CONNECT_SESSION=${user.session}; XSRF-TOKEN=${user.xsrf}`,
    'X-XSRF-TOKEN': user.xsrf,
  }
}

/** USERS people in rooms of ROOM_SIZE: the first of each room creates a server, the others join it. */
export function setup() {
  const users = []
  let room = null
  for (let i = 0; i < USERS; i++) {
    const { jar, userId } = signUp(i)
    const user = { userId, session: cookie(jar, 'CONNECT_SESSION'), xsrf: cookie(jar, 'XSRF-TOKEN') }
    if (i % ROOM_SIZE === 0) {
      const server = http.post(`${BASE}/api/v1/servers`, JSON.stringify({ name: `Room ${i / ROOM_SIZE}` }),
        { headers: headers(user) }).json()
      const channelId = server.channels.find((c) => c.kind === 'TEXT').id
      const invite = http.post(`${BASE}/api/v1/servers/${server.id}/invites`,
        JSON.stringify({ expiresInHours: 24, maxUses: 0 }), { headers: headers(user) }).json()
      room = { channelId, token: invite.token }
    } else {
      const joined = http.post(`${BASE}/api/v1/invites/${room.token}/join`, null, { headers: headers(user) })
      if (joined.status !== 200) throw new Error(`join ${i}: ${joined.status} ${joined.body}`)
    }
    users.push({ ...user, channelId: room.channelId })
  }
  return { users }
}

export default function (data) {
  const user = data.users[__VU - 1]
  const url = `${BASE.replace(/^http/, 'ws')}/ws/v1`

  ws.connect(url, { headers: { Cookie: `CONNECT_SESSION=${user.session}`, Origin: ORIGIN } }, (socket) => {
    socket.on('open', () => {
      socket.send(JSON.stringify({ type: 'subscribe', channelId: user.channelId }))
      socket.setInterval(() => socket.send(JSON.stringify({ type: 'ping' })), 25_000)
      // Spread the first sends so the rooms do not fire in lockstep.
      socket.setTimeout(() => {
        socket.setInterval(() => {
          const response = http.post(`${BASE}/api/v1/channels/${user.channelId}/messages`,
            JSON.stringify({ body: `lt|${Date.now()}|${__VU}` }),
            { headers: { ...headers(user), 'Idempotency-Key': uuid() }, tags: { name: 'send' } })
          check(response, { sent: (r) => r.status === 201 })
          sent.add(1)
        }, SEND_INTERVAL_S * 1000)
      }, Math.random() * SEND_INTERVAL_S * 1000)
      socket.setTimeout(() => socket.close(), DURATION_S * 1000)
    })

    socket.on('message', (raw) => {
      const frame = JSON.parse(raw)
      if (frame.type !== 'event' || frame.event.type !== 'message.created') return
      const body = frame.event.payload.body || ''
      if (!body.startsWith('lt|')) return
      delivery.add(Date.now() - Number(body.split('|')[1]))
      delivered.add(1)
    })
  })
}

function uuid() {
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
    const r = (Math.random() * 16) | 0
    return (c === 'x' ? r : (r & 0x3) | 0x8).toString(16)
  })
}
