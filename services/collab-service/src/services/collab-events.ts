import type { CursorPosition, UserAwareness } from './awareness';

// Canonical payloads for shared/events/schemas/collaboration-events.json. The
// socketId/displayName/color/cursor fields are kept for existing websocket clients.

export type UserLeftReason = 'navigated_away' | 'idle_timeout' | 'disconnected';

export interface TextPosition {
  line: number;
  column: number;
}

type Session = Pick<UserAwareness, 'sessionId' | 'userId'>;

const now = (): string => new Date().toISOString();

export function toTextPosition(text: string, index: number): TextPosition {
  const offset = Math.max(0, Math.floor(index));
  const before = text.slice(0, offset);
  return {
    line: before.split('\n').length - 1,
    column: offset - (before.lastIndexOf('\n') + 1),
  };
}

export function userJoinedEvent(
  documentId: string,
  user: UserAwareness,
  socketId: string,
) {
  return {
    eventType: 'user_joined',
    sessionId: user.sessionId,
    documentId,
    userId: user.userId,
    displayName: user.displayName,
    color: user.color,
    timestamp: now(),
    socketId,
  };
}

export function userLeftEvent(
  documentId: string,
  session: Session,
  socketId: string,
  reason: UserLeftReason,
) {
  return {
    eventType: 'user_left',
    sessionId: session.sessionId,
    documentId,
    userId: session.userId,
    reason,
    timestamp: now(),
    socketId,
  };
}

export function cursorMovedEvent(
  documentId: string,
  user: UserAwareness,
  socketId: string,
  text: string,
  cursor: CursorPosition,
  selection: CursorPosition | null,
) {
  return {
    eventType: 'cursor_moved',
    sessionId: user.sessionId,
    documentId,
    userId: user.userId,
    position: toTextPosition(text, cursor.index),
    timestamp: now(),
    socketId,
    displayName: user.displayName,
    color: user.color,
    cursor,
    selection,
  };
}

export function selectionChangedEvent(
  documentId: string,
  user: UserAwareness,
  socketId: string,
  text: string,
  selection: CursorPosition,
) {
  return {
    eventType: 'selection_changed',
    sessionId: user.sessionId,
    documentId,
    userId: user.userId,
    selection: {
      anchor: toTextPosition(text, selection.index),
      head: toTextPosition(text, selection.index + selection.length),
    },
    timestamp: now(),
    socketId,
  };
}
