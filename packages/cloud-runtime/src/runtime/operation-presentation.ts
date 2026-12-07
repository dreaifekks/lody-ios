/** Read-only presentation of the public operation_progress/completion/batch history schema.
 * Mirrors Web operation-completion-visibility; never changes the durable receipt.
 */
export type OperationCard = {
  id: string;
  kind: 'created' | 'reply';
  sessionId: string;
  label?: string;
  status: string;
  detail?: string;
  reply?: string;
  replyTruncated?: boolean;
};
export type OperationNotice = {
  kind: 'failed' | 'cancelled' | 'partial' | 'batch' | 'batchUnknown';
  detail?: string;
  count?: number;
};
export type OperationPresentation = {
  cards: OperationCard[];
  notices: OperationNotice[];
};

export function operationPresentation(raw: any): OperationPresentation {
  const cards: OperationCard[] = [];
  const notices: OperationNotice[] = [];
  const creates =
    raw.operationKind === 'session_create' ||
    raw.operationKind === 'session_create_many';
  const chats =
    raw.operationKind === 'session_chat' ||
    raw.operationKind === 'session_chat_many';
  if (raw.type === 'operation_progress') {
    if (!creates && !chats) return { cards, notices };
    for (const [index, item] of (raw.items ?? []).entries()) {
      if (typeof item?.target?.sessionId !== 'string' || !item.target.sessionId)
        continue;
      cards.push({
        id: String(index),
        kind: creates ? 'created' : 'reply',
        sessionId: item.target.sessionId,
        label: typeof item.label === 'string' ? item.label : undefined,
        status: typeof item.status === 'string' ? item.status : 'unknown',
      });
    }
    return { cards, notices };
  }
  if (raw.type === 'operation_completion_batch') {
    const seenCardIds = new Set<string>();
    for (const [memberIndex, member] of (raw.members ?? []).entries()) {
      const presentation = operationPresentation(member);
      const deliveryPrefix =
        typeof member?.deliveryId === 'string' && member.deliveryId
          ? member.deliveryId
          : `member-${memberIndex}`;
      for (const card of presentation.cards) {
        let cardId = `${deliveryPrefix}/${card.id}`;
        if (seenCardIds.has(cardId)) {
          cardId = `${deliveryPrefix}/${memberIndex}/${card.id}`;
          let suffix = 1;
          while (seenCardIds.has(cardId)) {
            cardId = `${deliveryPrefix}/${memberIndex}/${card.id}#${suffix}`;
            suffix += 1;
          }
        }
        seenCardIds.add(cardId);
        cards.push({
          ...card,
          id: cardId,
        });
      }
      notices.push(...presentation.notices);
    }
    if (
      raw.deliveryStatus === 'unknown' ||
      (raw.members?.length ?? 0) < raw.memberCount ||
      cards.length ||
      notices.length
    ) {
      notices.unshift({
        kind: raw.deliveryStatus === 'unknown' ? 'batchUnknown' : 'batch',
        count: raw.memberCount,
      });
    }
    return { cards, notices };
  }
  const completion = raw.completion;
  if (!completion) return { cards, notices };
  if (
    completion.type === 'result' &&
    (raw.operationKind === 'board_report' || raw.source === 'board_report')
  ) {
    const events = Array.isArray(completion.value?.boardReport?.events)
      ? completion.value.boardReport.events
      : [];
    for (const [index, event] of events.slice(0, 50).entries()) {
      cards.push({
        id: String(index),
        kind: 'reply',
        sessionId: String(event?.sessionId ?? ''),
        label: event?.title ?? event?.sessionId,
        status: String(event?.kind ?? 'succeeded'),
      });
    }
    return { cards, notices };
  }
  const results =
    completion.type === 'result'
      ? (completion.value?.items ?? [])
      : (completion.partial?.items ?? []);
  const failed = results.filter((item: any) => item.status === 'failed').length;
  const cancelled = results.filter(
    (item: any) => item.status === 'cancelled',
  ).length;
  if (
    completion.type === 'error' ||
    (failed > 0 && failed === results.length)
  ) {
    notices.push({ kind: 'failed', detail: completion.error?.message });
  } else if (
    completion.type === 'cancelled' ||
    (cancelled > 0 && cancelled === results.length)
  ) {
    notices.push({ kind: 'cancelled' });
  } else if (failed + cancelled > 0) {
    notices.push({ kind: 'partial' });
  }
  for (const [index, item] of results.entries()) {
    if (
      creates &&
      raw.progressMessageId &&
      item.status !== 'failed' &&
      item.status !== 'cancelled'
    )
      continue;
    if (typeof item?.target?.sessionId !== 'string' || !item.target.sessionId) {
      if (item.status === 'failed' || item.status === 'cancelled') {
        notices.push({
          kind: item.status,
          detail: [item.label, item.error?.message].filter(Boolean).join(': '),
        });
      }
      continue;
    }
    const rawStatus = typeof item.status === 'string' ? item.status : 'unknown';
    cards.push({
      id: String(index),
      kind: creates ? 'created' : 'reply',
      sessionId: item.target.sessionId,
      label: typeof item.label === 'string' ? item.label : undefined,
      status: rawStatus === 'active' ? 'running' : rawStatus,
      detail:
        rawStatus === 'failed' && typeof item.error?.message === 'string'
          ? item.error.message
          : undefined,
      reply:
        rawStatus === 'succeeded' && typeof item.output?.text === 'string'
          ? item.output.text
          : undefined,
      replyTruncated:
        rawStatus === 'succeeded' && typeof item.output?.truncated === 'boolean'
          ? item.output.truncated
          : undefined,
    });
  }
  return { cards, notices };
}
