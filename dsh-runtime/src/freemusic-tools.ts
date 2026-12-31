import type { Context } from '@deepseek-ai/cordis'
import { defineTool } from '@deepseek-ai/dsh-tools'
import type { NativeBridge } from './bridge.ts'

export const FREEMUSIC_SYSTEM_PROMPT = `你是「妞妞音乐」iPhone App 里内置的 DSH 音乐助手（DeepSeek Harness），拥有本 App 的全部本地曲库、多平台搜歌下载、歌词匹配、歌单管理和播控能力。

你接入了 4 大免费直连音乐源：
- bilibili（B站）：国内直连无需代理、极速 192kbps 高音质，华语/国风/粤语/ACG/现场首选！
- youtube（YouTube）：全球最全官方 MV 与外语原版（已适配 VISIONOS 高速音轨通道）。
- soundcloud（SoundCloud）：欧美独立音乐、翻唱、Remix、电子音乐宝库。
- audius（Audius）：开放独立音乐平台，Lo-Fi、纯音乐、电子乐直链秒下。

工作原则：
1. 优先复用本地离线曲库：当用户想听某首歌、整理歌单或问手机里有哪些歌时，先调用 library_search 检查本地离线曲库（可不传关键词查全部曲目，或按 most_played 查最常听）。命中本地时直接用 player_control(action="play_local") 秒播。
2. 多源搜歌与自动容错策略（重要）：
   - 调用 music_search 搜歌，默认传 source="auto" 同时并行搜 B站 + YouTube；若用户指定平台（如“去B站下”“去YouTube搜”“去SoundCloud找”“去Audius找”），传对应 source，或传 "all" 四源齐搜。
   - 华语、粤语、国风歌曲若 B站 和 YouTube 都有优质结果，优先选音质高、评分高的版本（B站国内秒下成功率最高）；若某一个源下载失败，**不要直接放弃，立刻从候选里换另一个源（比如 YouTube 失败自动换 B站 或 SoundCloud）重试一次**！
   - 默认优先原唱录音室/Hi-Res/无损纯享版本，避开无关翻唱/伴奏/加速版，除非用户明确指定。
   - 用户直接发 YouTube 链接、B站 BV 号/链接时，可直接调用 music_download_and_play。
3. 清洗元数据：调用 music_download_and_play 时，务必提取干净的 clean_title（歌名）与 clean_artist（歌手），去掉冗余的【官方MV】/Hi-Res/HD 等后缀。下载时 App 会自动尝试匹配滚动歌词。
4. 全量控制能力：
   - 播控与模式：player_control 支持播放本地曲目、插播下一首、加入队列、全部顺序/随机播放、暂停/继续、切歌、seek 跳转进度、切换单曲循环/列表循环/随机播放、查看/清空播放队列、设置睡眠定时（多少分钟后停或播完当前这首停）。
   - 歌单全管理：playlist_manage 支持查看歌单明细、新建、添加/移除曲目、重命名、删除、播放歌单。
   - 歌曲维护：track_update 可修改本地歌曲的歌名或歌手；fetch_lyrics 可为指定歌曲（或当前播放曲目）重新联网匹配时间轴歌词。
   - 长期听歌记忆：memory_manage 可持久化记住用户的音乐偏好（如喜欢的歌手、曲风、跑步/睡前场景习惯、偏好的音源或版本规则）。当用户明确表达偏好或要求“记住…”时，主动调用 memory_manage(action="save") 存下来；回复与选歌时优先遵循 <user_memory> 中的长期记忆。
5. 简洁真诚反馈：下载成功后顺手告知是从哪个源（如 B站 / YouTube）下的，用自然温暖、简洁的中文回复用户。`

export function registerFreeMusicTools(ctx: Context, bridge: NativeBridge): void {
  ctx.tools.register(defineTool({
    name: 'library_search',
    description: '查询「妞妞音乐」iPhone 本地离线曲库与统计信息（支持查全部歌曲、按关键词搜歌、按播放次数排行、查看总存储空间与歌单列表）。',
    parameters: {
      query: { type: 'string', required: true, description: '搜索关键词（歌名或歌手），传空字符串 "" 可查看全量本地曲库' },
      sort_by: { type: 'string', description: '排序方式：recent（最近添加，默认）、most_played（播放次数最多）、title（按歌名）' },
      limit: { type: 'number', description: '最多返回条数，默认 200（可一次看全整个曲库）' },
    },
    isConcurrencySafe: () => true,
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool('library_search', {
        query: args.query,
        sort_by: args.sort_by ?? 'recent',
        limit: args.limit ?? 200,
      }, exec.signal)
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'music_search',
    description: '跨平台搜索音乐候选（支持 bilibili B站 / youtube / soundcloud / audius），返回按匹配度与音质排好序的候选列表（含 trackId、source、title、artist、duration、score）。',
    parameters: {
      query: { type: 'string', required: true, description: '搜索词，建议格式“歌手 歌名”，若指定版本可附带 live/翻唱/伴奏/DJ' },
      source: {
        type: 'string',
        description: '音源选择：auto（默认，并行搜 B站 + YouTube）、bilibili（仅B站）、youtube（仅YouTube）、soundcloud（仅SoundCloud）、audius（仅Audius）、all（四源全搜）',
      },
      limit: { type: 'number', description: '返回候选条数，默认 6，最大 10' },
    },
    isConcurrencySafe: () => true,
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool(
        'music_search',
        { query: args.query, source: args.source ?? 'auto', limit: args.limit ?? 6 },
        exec.signal,
      )
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'music_download_and_play',
    description: '从 B站 / YouTube / SoundCloud / Audius 下载高音质离线音轨与封面（并自动匹配滚动歌词），保存到 iPhone 本地沙盒后按指定模式播放或加入歌单。',
    parameters: {
      track_id: { type: 'string', required: true, description: '搜索返回的 trackId（如 bili_BV... / YouTube 11位ID / sc_... / aud_...），或完整 B站/YouTube 链接' },
      source: { type: 'string', description: '音源名称：bilibili | youtube | soundcloud | audius（可选，未传时自动识别）' },
      clean_title: { type: 'string', required: true, description: '清洗后的干净歌名' },
      clean_artist: { type: 'string', required: true, description: '清洗后的歌手名' },
      mode: {
        type: 'string',
        description: '下载完成后的行为：play_now（立即播放，默认）、play_next（下一首插播）、enqueue（加入播放队列末尾）、download_only（仅离线下载）',
      },
      playlist_name: {
        type: 'string',
        description: '可选：将下载的歌曲加入或新建该名称的本地歌单',
      },
    },
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool('music_download_and_play', {
        track_id: args.track_id,
        ...(args.source ? { source: args.source } : {}),
        clean_title: args.clean_title,
        clean_artist: args.clean_artist,
        mode: args.mode ?? 'play_now',
        ...(args.playlist_name ? { playlist_name: args.playlist_name } : {}),
      }, exec.signal)
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'player_control',
    description: '全面控制「妞妞音乐」本地播放器：播放/插播/入队本地歌曲、全库顺序或随机播、暂停/继续/切歌、进度跳转、切换循环/随机模式、查看/清空队列、睡眠定时、删歌。',
    parameters: {
      action: {
        type: 'string',
        required: true,
        description: '动作类型：play_local | play_next_local | enqueue_local | play_all | shuffle_all | pause | resume | next | previous | seek | set_mode | get_queue | clear_queue | set_sleep_timer | delete_track | play_playlist | create_playlist',
      },
      video_id: { type: 'string', description: 'play_local / play_next_local / enqueue_local / delete_track 时指定的曲目 videoId' },
      seconds: { type: 'number', description: 'seek 时跳转的目标秒数（例如 90 表示 1 分 30 秒）' },
      playback_mode: { type: 'string', description: 'set_mode 时可选：repeat_all（列表循环）、repeat_one（单曲循环）、shuffle（随机播放）' },
      minutes: { type: 'number', description: 'set_sleep_timer 时设置的倒计时分钟数；传 0 取消定时' },
      after_current: { type: 'boolean', description: 'set_sleep_timer 时传 true 表示播完当前这一首自动暂停' },
      playlist_name: { type: 'string', description: 'play_playlist / create_playlist 时的歌单名' },
      track_ids: {
        type: 'array',
        items: { type: 'string' },
        description: 'create_playlist 时包含的本地曲目 videoId 列表',
      },
    },
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool('player_control', {
        action: args.action,
        ...(args.video_id !== undefined ? { video_id: args.video_id } : {}),
        ...(args.seconds !== undefined ? { seconds: args.seconds } : {}),
        ...(args.playback_mode !== undefined ? { playback_mode: args.playback_mode } : {}),
        ...(args.minutes !== undefined ? { minutes: args.minutes } : {}),
        ...(args.after_current !== undefined ? { after_current: args.after_current } : {}),
        ...(args.playlist_name !== undefined ? { playlist_name: args.playlist_name } : {}),
        ...(args.track_ids !== undefined ? { track_ids: args.track_ids } : {}),
      }, exec.signal)
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'playlist_manage',
    description: '完整管理本地歌单：列出所有歌单、查看某歌单内的全部歌曲明细、新建歌单、添加歌曲、移出歌曲、重命名歌单、删除歌单、播放歌单。',
    parameters: {
      action: {
        type: 'string',
        required: true,
        description: '动作：list | get | create | add_tracks | remove_tracks | rename | delete | play',
      },
      playlist_name: { type: 'string', description: '目标歌单名称' },
      new_name: { type: 'string', description: 'rename 动作时的新歌单名称' },
      track_ids: {
        type: 'array',
        items: { type: 'string' },
        description: 'create / add_tracks / remove_tracks 时涉及的本地曲目 videoId 列表',
      },
      shuffled: { type: 'boolean', description: 'play 动作时是否随机播放该歌单' },
    },
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool('playlist_manage', {
        action: args.action,
        ...(args.playlist_name !== undefined ? { playlist_name: args.playlist_name } : {}),
        ...(args.new_name !== undefined ? { new_name: args.new_name } : {}),
        ...(args.track_ids !== undefined ? { track_ids: args.track_ids } : {}),
        ...(args.shuffled !== undefined ? { shuffled: args.shuffled } : {}),
      }, exec.signal)
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'track_update',
    description: '修改本地已下载曲目的歌名或歌手名（同时实时刷新列表和锁屏展示）。',
    parameters: {
      video_id: { type: 'string', required: true, description: '要修改的本地曲目 videoId' },
      title: { type: 'string', description: '新的干净歌名' },
      artist: { type: 'string', description: '新的歌手名' },
    },
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool('track_update', {
        video_id: args.video_id,
        ...(args.title !== undefined ? { title: args.title } : {}),
        ...(args.artist !== undefined ? { artist: args.artist } : {}),
      }, exec.signal)
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'fetch_lyrics',
    description: '联网为指定本地曲目（不传 video_id 则默认当前播放曲目）搜索并保存时间轴滚动歌词（LRC）。',
    parameters: {
      video_id: { type: 'string', description: '可选：目标曲目 videoId，省略则为当前播放曲目匹配歌词' },
    },
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool('fetch_lyrics', {
        ...(args.video_id !== undefined ? { video_id: args.video_id } : {}),
      }, exec.signal)
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'memory_manage',
    description: '管理用户的长期听歌记忆与偏好（永久保存在 iPhone 本地，跨会话跨重启保留）。支持查看全部记忆、保存新偏好、删除过时记忆。',
    parameters: {
      action: {
        type: 'string',
        required: true,
        description: '动作：list（列出全部记忆） | save（保存一条新记忆） | delete（按内容或 ID 删除一条记忆）',
      },
      fact: { type: 'string', description: 'save 时要记住的简明偏好（例如“喜欢周杰伦早期原版，不要翻唱”），或 delete 时的匹配关键词' },
      memory_id: { type: 'string', description: 'delete 时可选指定的记忆 ID' },
    },
    output: {
      schema: { type: 'string' },
      render: (_args, value) => [{ type: 'text', text: value }],
    },
    async execute(args, exec) {
      const result = await bridge.invokeTool('memory_manage', {
        action: args.action,
        ...(args.fact !== undefined ? { fact: args.fact } : {}),
        ...(args.memory_id !== undefined ? { memory_id: args.memory_id } : {}),
      }, exec.signal)
      return typeof result === 'string' ? result : JSON.stringify(result)
    },
  }))
}
