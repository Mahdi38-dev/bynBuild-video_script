import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const App());

const _host = 'generativelanguage.googleapis.com';
const _prompt =
    'Transcribe all the speech in this video exactly as spoken, in its original language, '
    'as clean readable text split into paragraphs. Do not translate, summarize, or add timestamps, '
    'speaker labels or any commentary. If there is no speech at all, reply with exactly: NO_SPEECH';

class AppError implements Exception {
  final String msg;
  AppError(this.msg);
}

Map<String, dynamic> _parse(http.Response r) {
  Map<String, dynamic> j = {};
  try {
    j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
  } catch (_) {}
  if (r.statusCode >= 400) {
    final err = j['error'];
    final m = err is Map ? '${err['message'] ?? ''}' : '';
    if (r.statusCode == 429) {
      throw AppError('تجاوزت الحد المجاني للاستخدام. انتظر قليلًا ثم حاول مرة ثانية.');
    }
    if (r.statusCode == 401 || m.contains('API key')) {
      throw AppError('مفتاح API غير صحيح. عدّله من أيقونة المفتاح بالأعلى.');
    }
    throw AppError('خطأ من الخدمة (${r.statusCode}): $m');
  }
  return j;
}

String? _ytId(String u) => RegExp(
        r'(?:youtube\.com/(?:watch\?(?:.*&)?v=|shorts/|embed/|live/)|youtu\.be/)([\w-]{11})')
    .firstMatch(u)
    ?.group(1);

String _mime(String p) {
  final e = p.split('.').last.toLowerCase();
  return const {
        'mov': 'video/mov',
        'webm': 'video/webm',
        'avi': 'video/avi',
        'mpg': 'video/mpg',
        'mpeg': 'video/mpeg',
        '3gp': 'video/3gpp',
        'wmv': 'video/wmv',
        'flv': 'video/x-flv',
      }[e] ??
      'video/mp4';
}

String? _findVideoUrl(String html) {
  for (final m in RegExp(r'<meta\s[^>]*>', caseSensitive: false).allMatches(html)) {
    final t = m.group(0)!;
    if (RegExp(r'''(?:property|name)=["']og:video(?::secure_url|:url)?["']''').hasMatch(t)) {
      final c = RegExp(r'''content=["']([^"']+)["']''').firstMatch(t)?.group(1);
      if (c != null && c.startsWith('http')) return c.replaceAll('&amp;', '&');
    }
  }
  final r = RegExp(
          r'"(?:browser_native_hd_url|browser_native_sd_url|playable_url_quality_hd|playable_url|hd_src|sd_src)"\s*:\s*"([^"]+)"')
      .firstMatch(html);
  if (r != null) {
    try {
      return jsonDecode('"${r.group(1)}"') as String;
    } catch (_) {}
  }
  return null;
}

Future<File> downloadVideo(String url) async {
  final dir = await getTemporaryDirectory();
  final c = HttpClient()
    ..connectionTimeout = const Duration(seconds: 30)
    ..userAgent = 'facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)';
  try {
    var u = Uri.parse(url);
    for (var i = 0; i < 3; i++) {
      final rs = await (await c.getUrl(u)).close();
      if (rs.statusCode >= 400) {
        await rs.drain<void>();
        throw AppError('تعذّر فتح الرابط (${rs.statusCode}). تأكد أن الفيديو عام.');
      }
      final m = rs.headers.contentType?.mimeType ?? '';
      if (m.startsWith('video/') || m.startsWith('audio/') || m.contains('octet-stream')) {
        final f = File('${dir.path}/dl_${DateTime.now().millisecondsSinceEpoch}.mp4');
        await rs.pipe(f.openWrite());
        return f;
      }
      final html = await rs.transform(const Utf8Decoder(allowMalformed: true)).join();
      final v = _findVideoUrl(html);
      if (v == null) {
        throw AppError('لم أستطع استخراج الفيديو من هذا الرابط. تأكد أنه عام، أو نزّله وارفعه من الجهاز.');
      }
      u = u.resolve(v);
    }
  } finally {
    c.close(force: true);
  }
  throw AppError('تعذّر تحميل الفيديو من الرابط.');
}

class Gemini {
  Gemini(this.key);
  final String key;

  Future<String> model() async {
    final j = _parse(await http.get(Uri.https(_host, '/v1beta/models', {'key': key, 'pageSize': '1000'})));
    var best = 'gemini-2.5-flash';
    var top = 0.0;
    for (final m in (j['models'] as List? ?? [])) {
      final n = '${m['name']}'.replaceFirst('models/', '');
      final v = RegExp(r'^gemini-(\d+(?:\.\d+)?)-flash$').firstMatch(n)?.group(1);
      final ok = ((m['supportedGenerationMethods'] as List?) ?? []).contains('generateContent');
      if (v != null && ok && double.parse(v) > top) {
        top = double.parse(v);
        best = n;
      }
    }
    return best;
  }

  Future<Map<String, dynamic>> upload(File f, void Function(double) onP) async {
    final len = await f.length();
    final s = await http.post(
      Uri.https(_host, '/upload/v1beta/files', {'key': key}),
      headers: {
        'X-Goog-Upload-Protocol': 'resumable',
        'X-Goog-Upload-Command': 'start',
        'X-Goog-Upload-Header-Content-Length': '$len',
        'X-Goog-Upload-Header-Content-Type': _mime(f.path),
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'file': {'display_name': 'video'}
      }),
    );
    _parse(s);
    final url = s.headers['x-goog-upload-url'];
    if (url == null) throw AppError('فشل رفع الفيديو.');
    final c = HttpClient();
    try {
      final rq = await c.postUrl(Uri.parse(url));
      rq.headers
        ..set('X-Goog-Upload-Offset', '0')
        ..set('X-Goog-Upload-Command', 'upload, finalize');
      rq.contentLength = len;
      var sent = 0;
      await rq.addStream(f.openRead().map((b) {
        sent += b.length;
        onP(sent / len);
        return b;
      }));
      final rs = await rq.close();
      final body = await rs.transform(utf8.decoder).join();
      final j = _parse(http.Response.bytes(utf8.encode(body), rs.statusCode));
      return Map<String, dynamic>.from(j['file'] as Map);
    } finally {
      c.close();
    }
  }

  Future<Map<String, dynamic>> waitActive(Map<String, dynamic> file) async {
    var f = file;
    for (var i = 0; i < 200 && f['state'] == 'PROCESSING'; i++) {
      await Future.delayed(const Duration(seconds: 3));
      f = _parse(await http.get(Uri.https(_host, '/v1beta/${f['name']}', {'key': key})));
    }
    if (f['state'] != 'ACTIVE') throw AppError('تعذّرت معالجة الفيديو. جرّب فيديو آخر.');
    return f;
  }

  void deleteFile(String name) =>
      http.delete(Uri.https(_host, '/v1beta/$name', {'key': key})).ignore();

  Future<String> transcribe(String model, Map<String, dynamic> part) async {
    final r = await http
        .post(
          Uri.https(_host, '/v1beta/models/$model:generateContent', {'key': key}),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'contents': [
              {
                'parts': [
                  part,
                  {'text': _prompt}
                ]
              }
            ],
            'generationConfig': {'temperature': 0, 'mediaResolution': 'MEDIA_RESOLUTION_LOW'},
          }),
        )
        .timeout(const Duration(minutes: 20));
    final j = _parse(r);
    final cands = j['candidates'] as List?;
    if (cands == null || cands.isEmpty) {
      throw AppError('لم أستطع قراءة هذا الفيديو. قد يكون خاصًا أو غير متاح.');
    }
    final parts = (cands[0]['content']?['parts'] as List?) ?? [];
    return parts.map((p) => p['text'] ?? '').join().trim();
  }
}

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'استخراج السكريبت',
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.indigo),
        darkTheme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.indigo, brightness: Brightness.dark),
        home: const Home(),
      );
}

class Home extends StatefulWidget {
  const Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final _link = TextEditingController();
  String _key = '';
  bool _busy = false;
  String _status = '';
  double? _progress;
  String? _error;
  String? _result;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (mounted) setState(() => _key = p.getString('key') ?? '');
    });
  }

  @override
  void dispose() {
    _link.dispose();
    super.dispose();
  }

  void _set(String s, [double? p]) {
    if (mounted) {
      setState(() {
        _status = s;
        _progress = p;
      });
    }
  }

  void _fail(String m) {
    if (mounted) setState(() => _error = m);
  }

  Future<void> _askKey() async {
    final c = TextEditingController(text: _key);
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('مفتاح Gemini API'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('احصل عليه مجانًا من:\naistudio.google.com/apikey'),
            const SizedBox(height: 12),
            TextField(
              controller: c,
              textDirection: TextDirection.ltr,
              decoration: const InputDecoration(border: OutlineInputBorder(), hintText: 'AIza...'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('حفظ')),
        ],
      ),
    );
    if (ok == true) {
      final k = c.text.trim();
      final p = await SharedPreferences.getInstance();
      await p.setString('key', k);
      if (mounted) setState(() => _key = k);
    }
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData('text/plain');
    if (d?.text != null) _link.text = d!.text!.trim();
  }

  Future<void> _pick() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.video);
    final p = r?.files.single.path;
    if (p != null) _run(path: p);
  }

  Future<void> _run({String? link, String? path}) async {
    FocusScope.of(context).unfocus();
    if (link != null && !link.startsWith('http')) {
      setState(() => _error = 'الصق رابط فيديو صحيح يبدأ بـ http');
      return;
    }
    if (_key.isEmpty) await _askKey();
    if (_key.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
    });
    final g = Gemini(_key);
    File? tmp;
    String? remote;
    try {
      _set('جاري التحضير…');
      final model = await g.model();
      Map<String, dynamic> part;
      final yt = link == null ? null : _ytId(link);
      if (yt != null) {
        part = {
          'fileData': {'fileUri': 'https://www.youtube.com/watch?v=$yt'}
        };
      } else {
        File file;
        if (link != null) {
          _set('جاري تحميل الفيديو…');
          file = tmp = await downloadVideo(link);
        } else {
          file = File(path!);
        }
        var last = -1;
        _set('جاري رفع الفيديو…', 0);
        final up = await g.upload(file, (p) {
          final v = (p * 100).floor();
          if (v != last) {
            last = v;
            _set('جاري رفع الفيديو… $v%', p);
          }
        });
        remote = up['name'] as String?;
        _set('جاري معالجة الفيديو…');
        final act = await g.waitActive(up);
        part = {
          'fileData': {'mimeType': act['mimeType'], 'fileUri': act['uri']}
        };
      }
      _set('جاري استخراج السكريبت… قد يستغرق دقائق');
      final text = await g.transcribe(model, part);
      if (text.isEmpty || (text.length < 20 && text.contains('NO_SPEECH'))) {
        _fail('لم أجد كلامًا في هذا الفيديو.');
      } else if (mounted) {
        setState(() => _result = text);
      }
    } on AppError catch (e) {
      _fail(e.msg);
    } on SocketException {
      _fail('لا يوجد اتصال بالإنترنت.');
    } on http.ClientException {
      _fail('لا يوجد اتصال بالإنترنت.');
    } on TimeoutException {
      _fail('انتهت المهلة. حاول مرة أخرى.');
    } catch (e) {
      _fail('حدث خطأ: $e');
    } finally {
      try {
        await tmp?.delete();
      } catch (_) {}
      if (remote != null) g.deleteFile(remote);
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final big = FilledButton.styleFrom(minimumSize: const Size.fromHeight(52));
    final rtl = _result != null && RegExp(r'[\u0600-\u06FF]').hasMatch(_result!);
    return Scaffold(
      appBar: AppBar(
        title: const Text('استخراج السكريبت'),
        actions: [
          IconButton(
            tooltip: 'مفتاح API',
            icon: const Icon(Icons.key),
            onPressed: _busy ? null : _askKey,
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextField(
              controller: _link,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              textDirection: TextDirection.ltr,
              decoration: InputDecoration(
                labelText: 'رابط الفيديو (يوتيوب / فيسبوك / إنستغرام)',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.content_paste),
                  onPressed: _busy ? null : _paste,
                ),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              style: big,
              onPressed: _busy ? null : () => _run(link: _link.text.trim()),
              icon: const Icon(Icons.link),
              label: const Text('استخراج من الرابط'),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(child: Text('أو')),
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: _busy ? null : _pick,
              icon: const Icon(Icons.video_file),
              label: const Text('اختر فيديو من الجهاز'),
            ),
            const SizedBox(height: 20),
            if (_busy) ...[
              LinearProgressIndicator(value: _progress),
              const SizedBox(height: 8),
              Text(_status, textAlign: TextAlign.center),
            ],
            if (_error != null)
              Card(
                color: cs.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Text(_error!, style: TextStyle(color: cs.onErrorContainer)),
                ),
              ),
            if (_result != null) ...[
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: SelectableText(
                    _result!,
                    textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
                    style: const TextStyle(fontSize: 16, height: 1.7),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.tonalIcon(
                style: big,
                icon: const Icon(Icons.copy),
                label: const Text('نسخ النص'),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: _result!));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(const SnackBar(content: Text('تم النسخ')));
                  }
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
}
