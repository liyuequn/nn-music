import assert from 'node:assert/strict'
import http from 'node:http'
import { createFreeMusicRuntime } from '../dist/freemusic-dsh-runtime.mjs'

/**
 * Starts a local mock DeepSeek OpenAI-compatible SSE server to verify the REAL
 * DeepSeek Harness (dsh) Cordis AgentLoop, SystemPrompt, ToolRuntime, and
 * DeepSeekMobileAdapter end-to-end (multi-step tool call -> result -> final answer).
 */
function startMockDeepSeekServer() {
  let step = 0
  const capturedRequests = []

  const server = http.createServer((req, res) => {
    const chunks = []
    req.on('data', (c) => chunks.push(c))
    req.on('end', () => {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'))
      capturedRequests.push(body)
      step += 1

      res.writeHead(200, {
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache',
      })

      const writeSse = (obj) => {
        res.write(`data: ${JSON.stringify(obj)}\n\n`)
      }

      if (step === 1) {
        // Step 1: Agent calls yt_search
        writeSse({
          choices: [{
            index: 0,
            delta: {
              role: 'assistant',
              tool_calls: [{
                index: 0,
                id: 'call_yt_search_1',
                type: 'function',
                function: { name: 'music_search', arguments: '{"query":"刘德华 男儿' },
              }],
            },
            finish_reason: null,
          }],
        })
        writeSse({
          choices: [{
            index: 0,
            delta: {
              tool_calls: [{
                index: 0,
                function: { arguments: '志","limit":5}' },
              }],
            },
            finish_reason: 'tool_calls',
          }],
        })
      } else if (step === 2) {
        // Step 2: Agent calls yt_download_and_play with cleaned metadata
        writeSse({
          choices: [{
            index: 0,
            delta: {
              role: 'assistant',
              tool_calls: [{
                index: 0,
                id: 'call_yt_dl_2',
                type: 'function',
                function: {
                  name: 'music_download_and_play',
                  arguments: JSON.stringify({
                    track_id: 'bili_BV1BZbSzZEGT',
                    source: 'bilibili',
                    clean_title: '男儿志',
                    clean_artist: '刘德华',
                    mode: 'play_now',
                  }),
                },
              }],
            },
            finish_reason: 'tool_calls',
          }],
        })
      } else {
        // Step 3: Final user-facing answer
        writeSse({
          choices: [{
            index: 0,
            delta: { role: 'assistant', content: '已为你下载并开始播放《男儿志》' },
            finish_reason: null,
          }],
        })
        writeSse({
          choices: [{
            index: 0,
            delta: { content: '— 刘德华。' },
            finish_reason: 'stop',
          }],
          usage: { prompt_tokens: 120, completion_tokens: 18, total_tokens: 138 },
        })
      }

      res.write('data: [DONE]\n\n')
      res.end()
    })
  })

  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address()
      resolve({
        baseURL: `http://127.0.0.1:${addr.port}/v1`,
        capturedRequests,
        close: () => new Promise((r) => server.close(r)),
      })
    })
  })
}

async function run() {
  const mockServer = await startMockDeepSeekServer()
  const events = []
  const toolInvocations = []

  const runtime = await createFreeMusicRuntime({
    baseURL: mockServer.baseURL,
    apiKey: 'sk-test-local',
    model: 'deepseek-chat',
    onEvent: (ev) => events.push(ev),
    onTool: async (name, args) => {
      toolInvocations.push({ name, args })
      if (name === 'music_search') {
        return {
          candidates: [
            {
              trackId: 'bili_BV1BZbSzZEGT',
              source: 'bilibili',
              title: '劉德華 Andy Lau - 男兒志 Official MV',
              artist: 'Andy Lau Official',
              duration: 245,
              score: 45,
            },
          ],
        }
      }
      if (name === 'music_download_and_play') {
        return {
          downloaded: true,
          played: true,
          source: 'B站',
          videoId: args.track_id,
          title: args.clean_title,
          artist: args.clean_artist,
          localPath: `Media/Tracks/${args.track_id}.m4a`,
        }
      }
      return { ok: true }
    },
  })

  try {
    await runtime.sendMessage('帮我下首刘德华的男儿志放一下', {
      nowPlaying: null,
      localTrackCount: 0,
      recentTracks: [],
    })
    await runtime.whenIdle()

    // Assertions: verify REAL DSH loop executed 3 LLM requests + 2 native tool invocations!
    assert.equal(mockServer.capturedRequests.length, 3, 'Expected 3 LLM turns (search -> download -> reply)')
    assert.equal(toolInvocations.length, 2, 'Expected 2 native tool calls')
    assert.equal(toolInvocations[0].name, 'music_search')
    assert.equal(toolInvocations[0].args.query, '刘德华 男儿志')
    assert.equal(toolInvocations[1].name, 'music_download_and_play')
    assert.equal(toolInvocations[1].args.track_id, 'bili_BV1BZbSzZEGT')
    assert.equal(toolInvocations[1].args.clean_title, '男儿志')
    assert.equal(toolInvocations[1].args.clean_artist, '刘德华')

    const streamedText = events
      .filter((e) => e.type === 'text_delta')
      .map((e) => e.text)
      .join('')
    assert.equal(streamedText, '已为你下载并开始播放《男儿志》— 刘德华。')

    const toolStarts = events.filter((e) => e.type === 'tool_start')
    const toolEnds = events.filter((e) => e.type === 'tool_end')
    assert.equal(toolStarts.length, 2, 'Expected 2 tool_start UI events')
    assert.equal(toolEnds.length, 2, 'Expected 2 tool_end UI events')

    // Verify DSH assembled system prompt and all 7 tool schemas on request 1
    const firstReq = mockServer.capturedRequests[0]
    assert.ok(firstReq.messages[0].role === 'system', 'System prompt should be message[0]')
    assert.ok(firstReq.messages[0].content.includes('妞妞音乐'), 'System prompt should contain 妞妞音乐 persona')
    const toolNames = firstReq.tools.map((t) => t.function.name).sort()
    assert.deepEqual(toolNames, [
      'fetch_lyrics',
      'library_search',
      'memory_manage',
      'music_download_and_play',
      'music_search',
      'player_control',
      'playlist_manage',
      'track_update',
    ])

    console.log('✅ PASS: On-device DSH Cordis runtime verified end-to-end (3 turns, 2 tool calls, SSE streaming)!')
  } finally {
    await runtime.dispose()
    await mockServer.close()
  }
}

run().catch((err) => {
  console.error('❌ FAIL:', err)
  process.exit(1)
})
