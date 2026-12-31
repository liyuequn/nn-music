import {
  LlmAdapter,
  LlmError,
  ToolCallId,
  type ContentBlock,
  type GenerateOptions,
  type LlmResolvedModelInfo,
  type RequestMessage,
  type StreamChunk,
} from '@deepseek-ai/dsh-llm'
import type { NativeBridge } from './bridge.ts'

export interface DeepSeekMobileConfig {
  baseURL: string
  apiKey?: string
  defaultModel: string
}

interface OpenAIMessage {
  role: 'system' | 'user' | 'assistant' | 'tool'
  content?: string | null
  reasoning_content?: string
  tool_call_id?: string
  tool_calls?: Array<{
    id: string
    type: 'function'
    function: {
      name: string
      arguments: string
    }
  }>
}

function extractText(blocks: readonly ContentBlock[]): string {
  return blocks
    .filter((b): b is Extract<ContentBlock, { type: 'text' }> => b.type === 'text')
    .map((b) => b.text)
    .join('\n')
}

function convertMessages(options: GenerateOptions): OpenAIMessage[] {
  const out: OpenAIMessage[] = []
  if (options.system) {
    out.push({ role: 'system', content: options.system })
  }

  for (const msg of options.messages as RequestMessage[]) {
    if (msg.role === 'system') {
      const text = extractText(msg.content)
      if (text) out.push({ role: 'system', content: text })
      continue
    }
    if (msg.role === 'user') {
      out.push({ role: 'user', content: extractText(msg.content) })
      continue
    }
    if (msg.role === 'assistant') {
      const textParts: string[] = []
      const reasoningParts: string[] = []
      const toolCalls: NonNullable<OpenAIMessage['tool_calls']> = []

      for (const block of msg.content) {
        if (block.type === 'text') textParts.push(block.text)
        else if (block.type === 'reasoning') reasoningParts.push(block.text)
        else if (block.type === 'tool-call') {
          toolCalls.push({
            id: String(block.id),
            type: 'function',
            function: {
              name: block.name,
              arguments: block.arguments,
            },
          })
        }
      }

      const item: OpenAIMessage = {
        role: 'assistant',
        content: textParts.length > 0 ? textParts.join('') : (toolCalls.length > 0 ? null : ''),
      }
      if (reasoningParts.length > 0) {
        item.reasoning_content = reasoningParts.join('')
      }
      if (toolCalls.length > 0) {
        item.tool_calls = toolCalls
      }
      out.push(item)
      continue
    }
    if (msg.role === 'tool') {
      out.push({
        role: 'tool',
        tool_call_id: String(msg.toolCallId),
        content: extractText(msg.content),
      })
    }
  }

  return out
}

interface ActiveToolCall {
  blockIndex: number
  id: string
  name: string
  arguments: string
}

/**
 * Browser / iOS WKWebView LlmAdapter for DeepSeek Harness (dsh).
 * Speaks OpenAI/DeepSeek Chat Completions SSE streaming over NativeBridge.fetchStream.
 */
export class DeepSeekMobileAdapter extends LlmAdapter {
  private config: DeepSeekMobileConfig

  constructor(
    private readonly bridge: NativeBridge,
    initialConfig: DeepSeekMobileConfig,
  ) {
    super()
    this.config = { ...initialConfig }
  }

  updateConfig(patch: Partial<DeepSeekMobileConfig>): void {
    this.config = { ...this.config, ...patch }
  }

  override async resolveModel(provider: string, model: string): Promise<LlmResolvedModelInfo> {
    return {
      provider,
      id: model,
      name: model,
      context: { contextWindow: 64_000 },
      defaultMaxTokens: 4096,
    }
  }

  async *stream(options: GenerateOptions): AsyncIterable<StreamChunk> {
    const base = this.config.baseURL.replace(/\/+$/, '')
    const url = base.endsWith('/chat/completions') ? base : `${base}/chat/completions`

    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'Accept': 'text/event-stream',
    }
    if (this.config.apiKey) {
      headers['Authorization'] = `Bearer ${this.config.apiKey}`
    } else if (this.bridge.hasWebKitBridge()) {
      // Sentinel instructing Swift NativeFetchProxy to inject the Keychain API key
      headers['Authorization'] = 'Bearer __KEYCHAIN__'
    }

    const body: Record<string, unknown> = {
      model: options.model || this.config.defaultModel,
      messages: convertMessages(options),
      stream: true,
      stream_options: { include_usage: true },
    }
    if (options.tools && options.tools.length > 0) {
      body.tools = options.tools.map((t) => ({
        type: 'function',
        function: {
          name: t.name,
          description: t.description,
          parameters: t.parameters,
        },
      }))
    }
    if (options.temperature !== undefined) body.temperature = options.temperature
    if (options.maxTokens !== undefined) body.max_tokens = options.maxTokens
    if (options.stop && options.stop.length > 0) body.stop = options.stop

    let nextBlockIndex = 0
    let reasoningIndex: number | undefined
    let reasoningText = ''
    let textIndex: number | undefined
    let textAccum = ''
    const toolCallsByChoiceIndex = new Map<number, ActiveToolCall>()
    let finishKind: 'stop' | 'tool-calls' | 'max-tokens' = 'stop'
    let usage: { inputTokens: number; outputTokens: number; totalTokens?: number } | undefined

    let lineBuffer = ''
    try {
      for await (const rawChunk of this.bridge.fetchStream(
        { url, method: 'POST', headers, body: JSON.stringify(body) },
        options.signal,
      )) {
        lineBuffer += rawChunk
        let newlineIdx = lineBuffer.indexOf('\n')
        while (newlineIdx !== -1) {
          const line = lineBuffer.slice(0, newlineIdx).trim()
          lineBuffer = lineBuffer.slice(newlineIdx + 1)
          newlineIdx = lineBuffer.indexOf('\n')

          if (!line.startsWith('data:')) continue
          const payload = line.slice(5).trim()
          if (!payload || payload === '[DONE]') continue

          let parsed: Record<string, unknown>
          try {
            parsed = JSON.parse(payload) as Record<string, unknown>
          } catch {
            continue
          }

          const rawUsage = parsed.usage as Record<string, number> | undefined
          if (rawUsage && typeof rawUsage.prompt_tokens === 'number') {
            usage = {
              inputTokens: rawUsage.prompt_tokens,
              outputTokens: rawUsage.completion_tokens ?? 0,
              totalTokens: rawUsage.total_tokens,
            }
          }

          const choices = parsed.choices as Array<Record<string, unknown>> | undefined
          const choice = choices?.[0]
          if (!choice) continue

          const delta = (choice.delta ?? {}) as Record<string, unknown>

          if (typeof delta.reasoning_content === 'string' && delta.reasoning_content.length > 0) {
            if (reasoningIndex === undefined) {
              reasoningIndex = nextBlockIndex++
              yield { type: 'block-start', index: reasoningIndex, blockType: 'reasoning' }
            }
            reasoningText += delta.reasoning_content
            yield { type: 'reasoning-delta', index: reasoningIndex, text: delta.reasoning_content }
          }

          if (typeof delta.content === 'string' && delta.content.length > 0) {
            if (reasoningIndex !== undefined) {
              yield {
                type: 'block-end',
                index: reasoningIndex,
                block: { type: 'reasoning', text: reasoningText },
              }
              reasoningIndex = undefined
            }
            if (textIndex === undefined) {
              textIndex = nextBlockIndex++
              yield { type: 'block-start', index: textIndex, blockType: 'text' }
            }
            textAccum += delta.content
            yield { type: 'text-delta', index: textIndex, text: delta.content }
          }

          const deltaToolCalls = delta.tool_calls as Array<{
            index?: number
            id?: string
            function?: { name?: string; arguments?: string }
          }> | undefined

          if (Array.isArray(deltaToolCalls)) {
            if (reasoningIndex !== undefined) {
              yield {
                type: 'block-end',
                index: reasoningIndex,
                block: { type: 'reasoning', text: reasoningText },
              }
              reasoningIndex = undefined
            }
            if (textIndex !== undefined) {
              yield {
                type: 'block-end',
                index: textIndex,
                block: { type: 'text', text: textAccum },
              }
              textIndex = undefined
            }

            for (const tc of deltaToolCalls) {
              const slot = tc.index ?? 0
              let active = toolCallsByChoiceIndex.get(slot)
              if (!active) {
                const blockIndex = nextBlockIndex++
                const id = tc.id || `call_${blockIndex}_${Date.now()}`
                const name = tc.function?.name || ''
                active = { blockIndex, id, name, arguments: '' }
                toolCallsByChoiceIndex.set(slot, active)
                yield { type: 'block-start', index: blockIndex, blockType: 'tool-call' }
              } else {
                if (tc.id) active.id = tc.id
                if (tc.function?.name) active.name += tc.function.name
              }
              const argDelta = tc.function?.arguments ?? ''
              active.arguments += argDelta
              yield {
                type: 'tool-call-delta',
                index: active.blockIndex,
                id: ToolCallId(active.id),
                ...(tc.function?.name ? { name: tc.function.name } : {}),
                argumentsDelta: argDelta,
              }
            }
          }

          const finishReason = choice.finish_reason
          if (finishReason === 'tool_calls') finishKind = 'tool-calls'
          else if (finishReason === 'length') finishKind = 'max-tokens'
          else if (finishReason === 'stop') finishKind = 'stop'
        }
      }
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err)
      const isAbort = options.signal?.aborted || /abort/i.test(message)
      throw new LlmError(message, isAbort ? 'ABORTED' : 'NETWORK_ERROR', { cause: err })
    }

    if (reasoningIndex !== undefined) {
      yield {
        type: 'block-end',
        index: reasoningIndex,
        block: { type: 'reasoning', text: reasoningText },
      }
    }
    if (textIndex !== undefined) {
      yield {
        type: 'block-end',
        index: textIndex,
        block: { type: 'text', text: textAccum },
      }
    }
    for (const tc of toolCallsByChoiceIndex.values()) {
      yield {
        type: 'block-end',
        index: tc.blockIndex,
        block: {
          type: 'tool-call',
          id: ToolCallId(tc.id),
          name: tc.name,
          arguments: tc.arguments || '{}',
        },
      }
    }
    if (toolCallsByChoiceIndex.size > 0) {
      finishKind = 'tool-calls'
    }
    if (usage) {
      yield { type: 'usage', usage }
    }
    yield { type: 'finish', reason: { kind: finishKind } }
  }
}
