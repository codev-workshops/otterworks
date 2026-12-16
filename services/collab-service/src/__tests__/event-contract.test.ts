import { readFileSync } from 'fs';
import { createServer } from 'http';
import { join } from 'path';
import { randomUUID } from 'crypto';
import Ajv from 'ajv';
import addFormats from 'ajv-formats';
import jwt from 'jsonwebtoken';
import { Server as SocketIOServer } from 'socket.io';
import { io as clientIO, Socket as ClientSocket } from 'socket.io-client';
import { CollaborationManager } from '../handlers/collaboration';
import { PresenceHandler } from '../handlers/presence';
import { MetricsCollector } from '../metrics';
import { createAuthMiddleware } from '../middleware/auth';
import { AwarenessService } from '../services/awareness';
import { DocumentStore } from '../services/document-store';
import { RedisAdapter } from '../services/redis-adapter';

// Contract: collaboration events emitted over Socket.IO must validate against
// shared/events/schemas/collaboration-events.json.
const schema = JSON.parse(
  readFileSync(
    join(__dirname, '../../../../shared/events/schemas/collaboration-events.json'),
    'utf8',
  ),
);
const ajv = new Ajv({ allErrors: true, strict: false });
addFormats(ajv);
const validators = new Map(
  Object.values(
    schema.definitions as Record<
      string,
      { properties: { eventType: { const: string } } }
    >,
  ).map((definition) => [definition.properties.eventType.const, ajv.compile(definition)]),
);

function expectConforms(event: Record<string, unknown>, eventType: string): void {
  expect(event.eventType).toBe(eventType);
  const validate = validators.get(eventType);
  expect(validate).toBeDefined();
  const valid = validate!(event);
  expect(validate!.errors ?? []).toEqual([]);
  expect(valid).toBe(true);
}

const JWT_SECRET = 'test-secret-key-for-event-contract';

const mockRedis = {
  get: jest.fn().mockResolvedValue(null),
  set: jest.fn().mockResolvedValue(undefined),
  del: jest.fn().mockResolvedValue(undefined),
  hset: jest.fn().mockResolvedValue(undefined),
  hget: jest.fn().mockResolvedValue(null),
  hgetall: jest.fn().mockResolvedValue({}),
  hdel: jest.fn().mockResolvedValue(undefined),
  hincrby: jest.fn().mockResolvedValue(1),
  lpush: jest.fn().mockResolvedValue(undefined),
  lrange: jest.fn().mockResolvedValue([]),
  ltrim: jest.fn().mockResolvedValue(undefined),
  llen: jest.fn().mockResolvedValue(0),
  expire: jest.fn().mockResolvedValue(undefined),
  publish: jest.fn().mockResolvedValue(undefined),
  subscribe: jest.fn().mockResolvedValue(undefined),
  connect: jest.fn().mockResolvedValue(undefined),
  disconnect: jest.fn(),
  ping: jest.fn().mockResolvedValue(true),
} as unknown as jest.Mocked<RedisAdapter>;

const mockLogger = {
  info: jest.fn(),
  warn: jest.fn(),
  error: jest.fn(),
  debug: jest.fn(),
  fatal: jest.fn(),
  trace: jest.fn(),
  child: jest.fn().mockReturnThis(),
  level: 'info',
} as never;

describe('collaboration event contract', () => {
  let io: SocketIOServer;
  let httpServer: ReturnType<typeof createServer>;
  let manager: CollaborationManager;
  let port: number;

  beforeAll((done) => {
    httpServer = createServer();
    io = new SocketIOServer(httpServer, { cors: { origin: '*' } });
    io.use(createAuthMiddleware(JWT_SECRET, mockLogger));
    const awareness = new AwarenessService(mockLogger);
    manager = new CollaborationManager({
      io,
      documentStore: new DocumentStore(mockRedis, mockLogger),
      awareness,
      presenceHandler: new PresenceHandler(awareness, mockLogger),
      metrics: new MetricsCollector(),
      logger: mockLogger,
      persistIntervalMs: 600000,
      snapshotIntervalMs: 600000,
    });
    manager.start();
    httpServer.listen(0, () => {
      const addr = httpServer.address();
      port = typeof addr === 'object' && addr ? addr.port : 0;
      done();
    });
  });

  afterAll((done) => {
    manager.stop();
    io.close();
    httpServer.close(done);
  });

  function connect(userId: string, name: string): Promise<ClientSocket> {
    const token = jwt.sign({ sub: userId, name, email: `${name}@test.com` }, JWT_SECRET); // nosemgrep: javascript.jsonwebtoken.security.jwt-hardcode.hardcoded-jwt-secret
    return new Promise((resolve, reject) => {
      const client = clientIO(`http://localhost:${port}`, {
        auth: { token },
        transports: ['websocket'],
      });
      client.on('connect', () => resolve(client));
      client.on('connect_error', reject);
    });
  }

  function join(client: ClientSocket, documentId: string): Promise<void> {
    return new Promise((resolve) =>
      client.emit('join-document', { documentId }, () => resolve()),
    );
  }

  function next<T>(client: ClientSocket, event: string): Promise<T> {
    return new Promise((resolve) => client.once(event, (data: T) => resolve(data)));
  }

  it('user-joined, cursor/selection and user-left payloads conform', async () => {
    const documentId = randomUUID();
    const alice = await connect(randomUUID(), 'alice');
    const bobId = randomUUID();
    const bob = await connect(bobId, 'bob');
    await join(alice, documentId);

    const joined = next<Record<string, unknown>>(alice, 'user-joined');
    await join(bob, documentId);
    const joinedEvent = await joined;
    expectConforms(joinedEvent, 'user_joined');
    expect(joinedEvent.userId).toBe(bobId);
    expect(joinedEvent.documentId).toBe(documentId);

    const cursor = next<Record<string, unknown>>(alice, 'cursor-update');
    const selection = next<Record<string, unknown>>(alice, 'selection-changed');
    bob.emit('cursor-update', {
      documentId,
      cursor: { index: 4, length: 0 },
      selection: { index: 1, length: 3 },
    });
    const cursorEvent = await cursor;
    expectConforms(cursorEvent, 'cursor_moved');
    expect(cursorEvent.position).toEqual({ line: 0, column: 4 });
    // Legacy index/length payload stays for existing clients.
    expect(cursorEvent.cursor).toEqual({ index: 4, length: 0 });
    const selectionEvent = await selection;
    expectConforms(selectionEvent, 'selection_changed');
    expect(selectionEvent.selection).toEqual({
      anchor: { line: 0, column: 1 },
      head: { line: 0, column: 4 },
    });
    expect(selectionEvent.sessionId).toBe(cursorEvent.sessionId);

    const left = next<Record<string, unknown>>(alice, 'user-left');
    bob.emit('leave-document', { documentId });
    const leftEvent = await left;
    expectConforms(leftEvent, 'user_left');
    expect(leftEvent.reason).toBe('navigated_away');
    expect(leftEvent.sessionId).toBe(joinedEvent.sessionId);

    const rejoined = next<Record<string, unknown>>(alice, 'user-joined');
    await join(bob, documentId);
    await rejoined;
    const disconnected = next<Record<string, unknown>>(alice, 'user-left');
    bob.disconnect();
    const disconnectedEvent = await disconnected;
    expectConforms(disconnectedEvent, 'user_left');
    expect(disconnectedEvent.reason).toBe('disconnected');

    alice.disconnect();
  });
});
