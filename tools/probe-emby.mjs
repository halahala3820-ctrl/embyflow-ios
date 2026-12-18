#!/usr/bin/env node
/**
 * EmbyFlow P0 协议与数据契约自动化验证工具（严格只读，不修改服务器任何观影记录）
 *
 * 用法：
 *   $env:EMBY_USER="..."; $env:EMBY_PASS="..."; node emby-ios/tools/probe-emby.mjs https://v1.uhdnow.com
 */

const baseRaw = (process.argv[2] || 'https://v1.uhdnow.com').replace(/\/+$/, '');
const apiBase = baseRaw.toLowerCase().endsWith('/emby') ? baseRaw : `${baseRaw}/emby`;
const user = process.env.EMBY_USER || '';
const pass = process.env.EMBY_PASS || '';

const UA = 'EmbyFlow/0.1.0';
const deviceId = 'embyflow-p0-audit';
const LIST_FIELDS = 'Overview,ProductionYear,CommunityRating,OfficialRating,RunTimeTicks,Genres,ImageTags,BackdropImageTags,ParentBackdropImageTags,ParentBackdropItemId,UserData,MediaSources';
const DETAIL_FIELDS = LIST_FIELDS + ',People,Chapters,ProviderIds,OriginalTitle';

const results = [];
function record(name, pass, detail) {
  results.push({ name, pass, detail });
  const icon = pass ? 'PASS' : 'FAIL';
  console.log(`[${icon}] ${name}: ${detail}`);
}

function authHeader(userId = '', token = '') {
  let h = `Emby UserId="${userId}", Client="EmbyFlow", Device="WindowsAudit", DeviceId="${deviceId}", Version="0.1.0"`;
  if (token) h += `, Token="${token}"`;
  return h;
}

async function reqJSON(method, path, { token = '', userId = '', body = null } = {}) {
  const t0 = Date.now();
  const res = await fetch(`${apiBase}${path}`, {
    method,
    headers: {
      'User-Agent': UA,
      'X-Emby-Authorization': authHeader(userId, token),
      ...(token ? { 'X-Emby-Token': token } : {}),
      ...(body ? { 'Content-Type': 'application/json' } : {}),
      Accept: 'application/json',
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const ms = Date.now() - t0;
  const cfRay = res.headers.get('cf-ray') || '-';
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch {}
  return { status: res.status, ms, cfRay, headers: res.headers, json, text };
}

function validateMediaItemSchema(item, context) {
  const issues = [];
  if (typeof item?.Id !== 'string' || !item.Id) issues.push(`${context}.Id 非字符串`);
  if (typeof item?.Name !== 'string') issues.push(`${context}.Name 非字符串`);
  if (typeof item?.Type !== 'string') issues.push(`${context}.Type 非字符串`);
  if (item?.RunTimeTicks != null && typeof item.RunTimeTicks !== 'number') issues.push(`${context}.RunTimeTicks 非数字`);
  if (item?.MediaSources != null && !Array.isArray(item.MediaSources)) issues.push(`${context}.MediaSources 非数组`);
  if (Array.isArray(item?.MediaSources)) {
    for (const src of item.MediaSources) {
      if (typeof src.Id !== 'string') issues.push(`${context}.MediaSource.Id 非字符串`);
      if (Array.isArray(src.MediaStreams)) {
        for (const st of src.MediaStreams) {
          if (typeof st.Index !== 'number') issues.push(`${context}.MediaStream.Index 非数字`);
        }
      }
    }
  }
  return issues;
}

async function main() {
  console.log(`\n================ EmbyFlow P0 协议与线路全链路验证 ================`);
  console.log(`目标线路: ${baseRaw}（只读模式，绝不修改观看记录/收藏）\n`);

  // 1. Public Info
  const pub = await reqJSON('GET', '/System/Info/Public');
  const pubOk = pub.status === 200 && Boolean(pub.json?.ServerName);
  record(
    '1. 公开节点探针 (/System/Info/Public)',
    pubOk,
    `HTTP ${pub.status} · ${pub.ms}ms · ${pub.json?.ServerName || '?'} v${pub.json?.Version || '?'} · Server=${pub.headers.get('server') || '-'} · CF-RAY=${pub.cfRay}`
  );
  if (!pubOk) process.exit(1);

  if (!user || !pass) {
    console.log('\n未提供 EMBY_USER / EMBY_PASS，跳过鉴权后检查。');
    return;
  }

  // 2. Auth
  const auth = await reqJSON('POST', '/Users/AuthenticateByName', {
    body: { Username: user, Pw: pass },
  });
  const authOk = auth.status === 200 && typeof auth.json?.AccessToken === 'string' && typeof auth.json?.User?.Id === 'string';
  record(
    '2. 账号鉴权登录 (/Users/AuthenticateByName)',
    authOk,
    authOk
      ? `HTTP 200 · ${auth.ms}ms · UserId=${auth.json.User.Id.slice(0, 6)}*** · TokenLen=${auth.json.AccessToken.length} · ServerId=${auth.json.ServerId || '-'}`
      : `HTTP ${auth.status} 登录失败`
  );
  if (!authOk) process.exit(1);

  const userId = auth.json.User.Id;
  const token = auth.json.AccessToken;

  // 3. Views
  const views = await reqJSON('GET', `/Users/${userId}/Views`, { token, userId });
  const viewItems = views.json?.Items || [];
  const viewIssues = viewItems.flatMap((v, i) => validateMediaItemSchema(v, `View[${i}]`));
  record(
    '3. 媒体库列表 (/Users/{id}/Views)',
    views.status === 200 && Array.isArray(views.json?.Items) && viewIssues.length === 0,
    `HTTP ${views.status} · ${views.ms}ms · 共 ${viewItems.length} 个库: ${viewItems.map((v) => `${v.Name}(${v.CollectionType || 'other'})`).join(', ')}` + (viewIssues.length ? ` | 问题: ${viewIssues.join('; ')}` : '')
  );

  // 4. Hero items
  const hero = await reqJSON(
    'GET',
    `/Users/${userId}/Items?Recursive=true&IncludeItemTypes=Movie,Series&SortBy=Random&ImageTypes=Backdrop&Limit=8&Fields=${encodeURIComponent(LIST_FIELDS)}`,
    { token, userId }
  );
  const heroItems = hero.json?.Items || [];
  const heroIssues = heroItems.flatMap((it, i) => validateMediaItemSchema(it, `Hero[${i}]`));
  record(
    '4. 首页轮播查询 (Hero Random Backdrop)',
    hero.status === 200 && heroItems.length > 0 && heroIssues.length === 0,
    `HTTP ${hero.status} · ${hero.ms}ms · 返回 ${heroItems.length} 条 · Total=${hero.json?.TotalRecordCount ?? '?'}` + (heroIssues.length ? ` | 问题: ${heroIssues.join('; ')}` : '')
  );

  // 5. Resume items
  const resume = await reqJSON(
    'GET',
    `/Users/${userId}/Items/Resume?Limit=16&Recursive=true&MediaTypes=Video&Fields=${encodeURIComponent(LIST_FIELDS)}`,
    { token, userId }
  );
  const resumeItems = resume.json?.Items || [];
  const resumeIssues = resumeItems.flatMap((it, i) => validateMediaItemSchema(it, `Resume[${i}]`));
  record(
    '5. 继续观看接口 (/Items/Resume)',
    resume.status === 200 && Array.isArray(resume.json?.Items) && resumeIssues.length === 0,
    `HTTP ${resume.status} · ${resume.ms}ms · 返回 ${resumeItems.length} 条`
  );

  // 6. Latest items for first browsable view
  const browsableView = viewItems.find((v) => !['livetv', 'music', 'audiobooks', 'books', 'playlists', 'folders'].includes((v.CollectionType || '').toLowerCase()));
  if (browsableView) {
    const latest = await reqJSON(
      'GET',
      `/Users/${userId}/Items/Latest?ParentId=${browsableView.Id}&Limit=12&Fields=${encodeURIComponent(LIST_FIELDS)}`,
      { token, userId }
    );
    const isArr = Array.isArray(latest.json);
    const latestIssues = isArr ? latest.json.flatMap((it, i) => validateMediaItemSchema(it, `Latest[${i}]`)) : ['返回体不是顶层数组'];
    record(
      `6. 媒体库最新内容 (/Items/Latest · ${browsableView.Name})`,
      latest.status === 200 && isArr && latestIssues.length === 0,
      `HTTP ${latest.status} · ${latest.ms}ms · 顶层数组=${isArr} · 返回 ${isArr ? latest.json.length : 0} 条`
    );
  }

  // 7. Series -> Seasons -> Episodes & Movie Detail
  const seriesSample = await reqJSON(
    'GET',
    `/Users/${userId}/Items?Recursive=true&IncludeItemTypes=Series&Limit=1&Fields=${encodeURIComponent(LIST_FIELDS)}`,
    { token, userId }
  );
  const firstSeries = seriesSample.json?.Items?.[0];
  let sampleEpisode = null;
  if (firstSeries) {
    const seasons = await reqJSON('GET', `/Shows/${firstSeries.Id}/Seasons?UserId=${userId}&Fields=${encodeURIComponent(LIST_FIELDS)}`, { token, userId });
    const firstSeason = seasons.json?.Items?.[0];
    let epCount = 0;
    let epIssues = [];
    if (firstSeason) {
      const eps = await reqJSON('GET', `/Shows/${firstSeries.Id}/Episodes?UserId=${userId}&SeasonId=${firstSeason.Id}&Fields=${encodeURIComponent(DETAIL_FIELDS)}`, { token, userId });
      const epList = eps.json?.Items || [];
      epCount = epList.length;
      sampleEpisode = epList[0] || null;
      epIssues = epList.slice(0, 5).flatMap((e, i) => validateMediaItemSchema(e, `Episode[${i}]`));
    }
    record(
      '7. 剧集/季/单集层级链路 (Series -> Seasons -> Episodes)',
      seasons.status === 200 && epCount > 0 && epIssues.length === 0,
      `剧集《${firstSeries.Name}》· ${seasons.json?.Items?.length || 0} 季 · 首季 ${epCount} 集` + (epIssues.length ? ` | 问题: ${epIssues.join('; ')}` : '')
    );
  } else {
    record('7. 剧集/季/单集层级链路', true, '当前账号无剧集条目（跳过）');
  }

  // 8. Movie sample + Detail + PlaybackInfo
  const movieSample = await reqJSON(
    'GET',
    `/Users/${userId}/Items?Recursive=true&IncludeItemTypes=Movie&Limit=5&Fields=${encodeURIComponent(LIST_FIELDS)}`,
    { token, userId }
  );
  const movies = movieSample.json?.Items || [];
  const playableItem = movies[0] || sampleEpisode;
  if (playableItem) {
    const detail = await reqJSON('GET', `/Users/${userId}/Items/${playableItem.Id}?Fields=${encodeURIComponent(DETAIL_FIELDS)}`, { token, userId });
    const detailIssues = validateMediaItemSchema(detail.json, 'Detail');
    record(
      '8. 影片详情 Schema 校验 (/Users/{id}/Items/{itemId})',
      detail.status === 200 && detailIssues.length === 0,
      `《${detail.json?.Name}》· 演职员=${detail.json?.People?.length ?? 0} · 章节=${detail.json?.Chapters?.length ?? 0} · 版本数=${detail.json?.MediaSources?.length ?? 0}`
    );

    const pb = await reqJSON('POST', `/Items/${playableItem.Id}/PlaybackInfo?UserId=${userId}`, {
      token,
      userId,
      body: {
        UserId: userId,
        MaxStreamingBitrate: 400000000,
        AutoOpenLiveStream: true,
        EnableDirectPlay: true,
        EnableDirectStream: true,
        EnableTranscoding: false,
      },
    });
    const sources = pb.json?.MediaSources || [];
    const src = sources[0];
    const containers = movies.flatMap((m) => (m.MediaSources || []).map((s) => s.Container)).filter(Boolean);
    const videoStream = (src?.MediaStreams || []).find((s) => s.Type === 'Video');
    const audioStreams = (src?.MediaStreams || []).filter((s) => s.Type === 'Audio');
    const subStreams = (src?.MediaStreams || []).filter((s) => s.Type === 'Subtitle');
    const maskedDirect = (src?.DirectStreamUrl || '(无)').replace(/api_key=[^&]+/gi, 'api_key=***');
    const subCodecs = [...new Set(subStreams.map((s) => `${s.Codec || '?'}${s.IsExternal ? '(外)' : '(内)'}`))].join('/');
    record(
      '9. 播放信息与编码规格 (/Items/{id}/PlaybackInfo)',
      pb.status === 200 && Boolean(src),
      `HTTP ${pb.status} · ${pb.ms}ms · 容器=${src?.Container} (抽样分布: ${[...new Set(containers)].join('/')}) · DirectPlay=${src?.SupportsDirectPlay} · DirectStreamUrl=${maskedDirect} · 视频=${videoStream?.Codec || '?'} ${videoStream?.Width || '?'}x${videoStream?.Height || '?'} ${videoStream?.VideoRangeType || videoStream?.VideoRange || 'SDR'} · 音轨=${audioStreams.length}(${audioStreams.slice(0, 3).map((a) => a.Codec).join('/')}) · 字幕=${subStreams.length}[${subCodecs || '无'}]`
    );

    // 10. Direct Stream + 302 Redirect + Token Isolation + Range Test
    if (src) {
      let streamUrl;
      if (src.DirectStreamUrl) {
        streamUrl = src.DirectStreamUrl.startsWith('http')
          ? src.DirectStreamUrl
          : `${baseRaw}${src.DirectStreamUrl.startsWith('/') ? '' : '/'}${src.DirectStreamUrl}`;
      } else {
        const ext = src.Container ? `.${src.Container}` : '';
        streamUrl = `${apiBase}/Videos/${playableItem.Id}/stream${ext}?Static=true&MediaSourceId=${encodeURIComponent(src.Id)}`;
      }

      const tStream0 = Date.now();
      const step1 = await fetch(streamUrl, {
        method: 'GET',
        redirect: 'manual',
        headers: {
          'User-Agent': UA,
          'X-Emby-Token': token,
          Range: 'bytes=0-1023',
        },
      });
      const step1Ms = Date.now() - tStream0;
      const loc = step1.headers.get('location');

      if ([301, 302, 303, 307, 308].includes(step1.status) && loc) {
        const resolved = new URL(loc, streamUrl);
        const sameOrigin = resolved.origin === new URL(baseRaw).origin;
        const tStep2 = Date.now();
        // Follow redirect WITHOUT X-Emby-Token if off-origin (testing our OriginTokenPolicy!)
        const step2 = await fetch(resolved.toString(), {
          method: 'GET',
          redirect: 'follow',
          headers: {
            'User-Agent': UA,
            ...(sameOrigin ? { 'X-Emby-Token': token } : {}),
            Range: 'bytes=0-1023',
          },
        });
        const buf = await step2.arrayBuffer();
        const step2Ms = Date.now() - tStep2;
        const rangeOk = step2.status === 206 && buf.byteLength === 1024;
        record(
          '10. 播放流 302 重定向 + Token 剥离 + Range 分块验证',
          rangeOk,
          `Emby返回 HTTP ${step1.status} (${step1Ms}ms) -> 落地 Host=${resolved.host} (同源=${sameOrigin}) -> 剥离Token拉取 Range 1KB 返回 HTTP ${step2.status} (${step2Ms}ms, 收到 ${buf.byteLength}B, Content-Range=${step2.headers.get('content-range') || '-'})`
        );
      } else {
        const buf = await step1.arrayBuffer();
        const ok = (step1.status === 206 || step1.status === 200) && buf.byteLength > 0;
        record(
          '10. 播放流直连 + Range 分块验证',
          ok,
          `HTTP ${step1.status} (${step1Ms}ms, 无302直连, 收到 ${buf.byteLength}B, Content-Range=${step1.headers.get('content-range') || '-'}, X-Stream-Cache=${step1.headers.get('x-stream-cache') || '-'})`
        );
      }
    }

    // 11. Image endpoint verification (compare jpeg vs webp & downscale behavior)
    const imgJpgUrl = `${apiBase}/Items/${playableItem.Id}/Images/Primary?maxWidth=360&quality=80`;
    const imgWebpUrl = `${apiBase}/Items/${playableItem.Id}/Images/Primary?maxWidth=360&quality=80&format=webp`;
    const tImg = Date.now();
    const [imgJpgRes, imgWebpRes] = await Promise.all([
      fetch(imgJpgUrl, { headers: { 'User-Agent': UA } }),
      fetch(imgWebpUrl, { headers: { 'User-Agent': UA } }),
    ]);
    const [imgJpgBuf, imgWebpBuf] = await Promise.all([imgJpgRes.arrayBuffer(), imgWebpRes.arrayBuffer()]);
    record(
      '11. 海报图片缩放与 WebP 验证 (/Items/{id}/Images/Primary)',
      imgJpgRes.status === 200 && imgJpgBuf.byteLength > 1000,
      `JPEG=${(imgJpgBuf.byteLength / 1024).toFixed(1)}KB (${imgJpgRes.headers.get('content-type')}) | WebP=${(imgWebpBuf.byteLength / 1024).toFixed(1)}KB (${imgWebpRes.headers.get('content-type')}) · ${Date.now() - tImg}ms`
    );
  }

  const passed = results.filter((r) => r.pass).length;
  console.log(`\n================ 汇总: ${passed}/${results.length} 项通过 ================\n`);
  if (passed < results.length) process.exit(1);
}

main().catch((err) => {
  console.error('验证脚本异常:', err.message);
  process.exit(1);
});
