import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const channel = MethodChannel('video_script_extractor/audio');

void main() => runApp(const ScriptApp());

class ScriptApp extends StatelessWidget {
  const ScriptApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'استخراج السكريبت',
    theme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF6750A4)),
      scaffoldBackgroundColor: const Color(0xFFF8F7FC),
      fontFamily: 'Roboto',
    ),
    home: const HomePage(),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final urlController = TextEditingController();
  final keyController = TextEditingController();
  String transcript = '';
  String fileName = '';
  String? error;
  bool busy = false;
  bool showKey = false;

  @override
  void initState() {
    super.initState();
    _loadKey();
  }

  Future<void> _loadKey() async {
    final p = await SharedPreferences.getInstance();
    keyController.text = p.getString('api_key') ?? '';
  }

  Future<void> _saveKey() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('api_key', keyController.text.trim());
  }

  Future<void> _chooseVideo() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.video, allowMultiple: false, withData: false);
    if (result == null || result.files.single.path == null) return;
    setState(() { fileName = result.files.single.name; error = null; });
    await _transcribe(File(result.files.single.path!));
  }

  Future<void> _processUrl() async {
    final raw = urlController.text.trim();
    if (raw.isEmpty) {
      setState(() => error = 'أدخل رابط الفيديو أولاً.');
      return;
    }
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasScheme || !['http', 'https'].contains(uri.scheme)) {
      setState(() => error = 'الرابط غير صحيح.');
      return;
    }
    final host = uri.host.toLowerCase();
    if (host.contains('youtube.com') || host.contains('youtu.be') ||
        host.contains('facebook.com') || host.contains('fb.watch') ||
        host.contains('instagram.com')) {
      setState(() => error =
        'روابط YouTube وFacebook وInstagram لا يمكن تنزيلها مباشرة من التطبيق. استخدم ملف الفيديو، أو رابطاً مباشراً لملف فيديو يمكن تنزيله دون تسجيل دخول.');
      return;
    }
    setState(() { busy = true; error = null; transcript = ''; });
    File? temp;
    try {
      final response = await http.get(uri).timeout(const Duration(minutes: 3));
      if (response.statusCode != 200) {
        throw Exception('تعذر تنزيل الفيديو (HTTP ${response.statusCode}).');
      }
      if (response.bodyBytes.isEmpty || response.bodyBytes.length > 200 * 1024 * 1024) {
        throw Exception('حجم الفيديو غير مناسب أو الملف فارغ (الحد 200 ميجابايت).');
      }
      final dir = await getTemporaryDirectory();
      temp = File('${dir.path}/video_${DateTime.now().millisecondsSinceEpoch}.mp4');
      await temp.writeAsBytes(response.bodyBytes);
      await _transcribe(temp, alreadyBusy: true);
    } catch (e) {
      if (mounted) setState(() { busy = false; error = _friendly(e); });
    } finally {
      try { await temp?.delete(); } catch (_) {}
    }
  }

  String _friendly(Object e) {
    final s = e.toString();
    if (s.contains('SocketException') || s.contains('Failed host lookup')) {
      return 'لا يوجد اتصال بالإنترنت. تحقق من الشبكة وحاول مجدداً.';
    }
    return s.replaceFirst('Exception: ', '');
  }

  Future<void> _transcribe(File video, {bool alreadyBusy = false}) async {
    final key = keyController.text.trim();
    if (key.isEmpty) {
      setState(() { busy = false; error = 'أدخل مفتاح OpenAI API من إعدادات المفتاح أولاً.'; });
      return;
    }
    if (!alreadyBusy) setState(() { busy = true; error = null; transcript = ''; });
    try {
      await _saveKey();
      final dir = await getTemporaryDirectory();
      final audio = File('${dir.path}/audio_${DateTime.now().millisecondsSinceEpoch}.m4a');
      try {
        await channel.invokeMethod('extractAudio', {
          'input': video.path, 'output': audio.path,
        });
        if (!await audio.exists() || await audio.length() == 0) {
          throw Exception('لم يتم العثور على مسار صوتي داخل الفيديو.');
        }
        final request = http.MultipartRequest(
          'POST', Uri.parse('https://api.openai.com/v1/audio/transcriptions'));
        request.headers['Authorization'] = 'Bearer $key';
        request.fields['model'] = 'gpt-4o-mini-transcribe';
        request.fields['language'] = 'ar';
        request.fields['prompt'] = 'اكتب الكلام المنطوق كما قيل حرفياً، دون تلخيص أو إعادة صياغة.';
        request.files.add(await http.MultipartFile.fromPath('file', audio.path,
          filename: 'audio.m4a'));
        final streamed = await request.send().timeout(const Duration(minutes: 5));
        final response = await http.Response.fromStream(streamed);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          String message = 'فشل استخراج النص (${response.statusCode}).';
          try {
            final body = jsonDecode(response.body);
            message = body['error']?['message'] ?? message;
          } catch (_) {}
          throw Exception(message);
        }
        final data = jsonDecode(response.body);
        final text = (data['text'] ?? '').toString().trim();
        if (text.isEmpty) throw Exception('لم يتم التعرف على كلام واضح في الفيديو.');
        if (mounted) setState(() { transcript = text; busy = false; error = null; });
      } finally {
        try { await audio.delete(); } catch (_) {}
      }
    } catch (e) {
      if (mounted) setState(() { busy = false; error = _friendly(e); });
    }
  }

  Future<void> _saveText() async {
    if (transcript.isEmpty) return;
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/script_${DateTime.now().millisecondsSinceEpoch}.txt');
    await file.writeAsString(transcript);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('تم حفظ النص في: ${file.path}')));
  }

  @override
  void dispose() {
    urlController.dispose();
    keyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      appBar: AppBar(title: const Text('استخراج السكريبت', style: TextStyle(fontWeight: FontWeight.bold))),
      body: SafeArea(child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: const Color(0xFFEDE7F6), borderRadius: BorderRadius.circular(24)),
            child: const Column(children: [
              Icon(Icons.graphic_eq_rounded, size: 48, color: Color(0xFF6750A4)),
              SizedBox(height: 12),
              Text('حوّل كلام الفيديو إلى نص', style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold)),
              SizedBox(height: 6),
              Text('استخراج حرفي للكلام المنطوق دون تلخيص أو إعادة صياغة.', textAlign: TextAlign.center),
            ]),
          ),
          const SizedBox(height: 22),
          FilledButton.icon(
            onPressed: busy ? null : _chooseVideo,
            icon: const Icon(Icons.video_library_outlined),
            label: const Text('اختر فيديو من الهاتف'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
          ),
          if (fileName.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('الفيديو المحدد: $fileName', style: const TextStyle(color: Colors.black54)),
          ],
          const SizedBox(height: 18),
          TextField(
            controller: urlController,
            textDirection: TextDirection.ltr,
            decoration: InputDecoration(
              hintText: 'https://...',
              labelText: 'أو رابط مباشر للفيديو',
              prefixIcon: const Icon(Icons.link),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
            ),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: busy ? null : _processUrl,
            icon: const Icon(Icons.download_outlined),
            label: const Text('استخراج من الرابط'),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
          ),
          const SizedBox(height: 18),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('إعداد مفتاح الخدمة'),
            subtitle: const Text('مطلوب لتشغيل تحويل الصوت إلى نص'),
            children: [
              TextField(
                controller: keyController,
                obscureText: !showKey,
                textDirection: TextDirection.ltr,
                decoration: InputDecoration(
                  hintText: 'OpenAI API key',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    onPressed: () => setState(() => showKey = !showKey),
                    icon: Icon(showKey ? Icons.visibility_off : Icons.visibility),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              const Text('يُحفظ المفتاح على هذا الجهاز ويُرسل إلى OpenAI لإجراء التفريغ الصوتي.',
                style: TextStyle(fontSize: 12, color: Colors.black54)),
              const SizedBox(height: 10),
              Align(alignment: Alignment.centerLeft, child: TextButton(
                onPressed: _saveKey, child: const Text('حفظ المفتاح'))),
            ],
          ),
          if (busy) ...[
            const SizedBox(height: 24),
            const Center(child: CircularProgressIndicator()),
            const SizedBox(height: 10),
            const Center(child: Text('جارٍ تحليل الفيديو واستخراج الكلام...')),
          ],
          if (error != null) ...[
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(14)),
              child: Text(error!, style: TextStyle(color: Colors.red.shade900)),
            ),
          ],
          if (transcript.isNotEmpty) ...[
            const SizedBox(height: 24),
            Row(children: [
              const Expanded(child: Text('النص المستخرج', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold))),
              IconButton(tooltip: 'نسخ', onPressed: () async {
                await Clipboard.setData(ClipboardData(text: transcript));
                if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم نسخ النص')));
              }, icon: const Icon(Icons.copy)),
              IconButton(tooltip: 'حفظ TXT', onPressed: _saveText, icon: const Icon(Icons.save_alt)),
            ]),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.black12)),
              child: SelectableText(transcript, style: const TextStyle(fontSize: 16, height: 1.8)),
            ),
          ],
          const SizedBox(height: 24),
        ],
      )),
    ),
  );
}
