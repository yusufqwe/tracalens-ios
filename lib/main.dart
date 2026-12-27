import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';

const String _defaultAnalyzeUrl = 'https://tracalens-api.onrender.com/analyze';
const int _maxUploadBytes = 20 * 1024 * 1024; // 20 MB

enum _AnalysisMode { photo, document, screenshot }

enum _ViewerMode { regions, compare, heatmap, original }

void main() {
  runApp(const FakeImageDetectorApp());
}

bool _isIpOrLocalhost(String host) {
  final lower = host.toLowerCase();
  if (lower == 'localhost') return true;
  return RegExp(r'^(\d{1,3}\.){3}\d{1,3}$').hasMatch(lower);
}

// Girilen URL veya IP adresini güvenli şekilde /analyze adresine çevirir
String? _normalizeAnalyzeUrl(String input) {
  String value = input.trim();
  if (value.isEmpty || RegExp(r'\s').hasMatch(value)) {
    return null;
  }

  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }

  if (!value.startsWith('http://') && !value.startsWith('https://')) {
    final authority = value.split('/').first;
    final hostPart = authority.split(':').first;
    final hasPort = authority.contains(':');
    final useHttp = _isIpOrLocalhost(hostPart) || hasPort;
    value = useHttp ? 'http://$value' : 'https://$value';
  }

  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty) {
    return null;
  }

  final int? finalPort =
      (uri.scheme == 'http' && !uri.hasPort && _isIpOrLocalhost(uri.host))
          ? 8000
          : (uri.hasPort ? uri.port : null);

  String path = uri.path;
  if (path.isEmpty || path == '/') {
    path = '/analyze';
  } else if (!path.endsWith('/analyze')) {
    path = '$path/analyze';
  }

  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: finalPort,
    path: path,
  ).toString();
}

Uri _buildHealthUri(String analyzeUrl) {
  final uri = Uri.parse(analyzeUrl);
  final path = uri.path.endsWith('/analyze')
      ? uri.path.substring(0, uri.path.length - '/analyze'.length)
      : uri.path;
  return uri.replace(path: path.isEmpty ? '/' : path);
}

double? _toDouble(dynamic value) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value);
  return null;
}

int? _toInt(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

List<String> _toStringList(dynamic value) {
  if (value is List) {
    return value
        .map((e) => e?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();
  }
  return const [];
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _modeToApiValue(_AnalysisMode mode) {
  switch (mode) {
    case _AnalysisMode.photo:
      return 'photo';
    case _AnalysisMode.document:
      return 'document';
    case _AnalysisMode.screenshot:
      return 'screenshot';
  }
}

class _SuspiciousRegion {
  final double x;
  final double y;
  final double w;
  final double h;
  final double intensity;
  final String type;
  final String label;

  const _SuspiciousRegion({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.intensity,
    required this.type,
    required this.label,
  });

  factory _SuspiciousRegion.fromMap(Map<dynamic, dynamic> map) {
    return _SuspiciousRegion(
      x: (_toDouble(map['x']) ?? 0.0).clamp(0.0, 1.0),
      y: (_toDouble(map['y']) ?? 0.0).clamp(0.0, 1.0),
      w: (_toDouble(map['w']) ?? 0.0).clamp(0.0, 1.0),
      h: (_toDouble(map['h']) ?? 0.0).clamp(0.0, 1.0),
      intensity: (_toDouble(map['intensity']) ?? 0.5).clamp(0.0, 1.0),
      type: map['type']?.toString() ?? 'ela_hotspot',
      label: map['label']?.toString() ?? 'Şüpheli Bölge',
    );
  }
}

List<_SuspiciousRegion> _parseRegions(dynamic value) {
  if (value is! List) return const [];
  final result = <_SuspiciousRegion>[];
  for (final item in value) {
    if (item is Map) {
      final region = _SuspiciousRegion.fromMap(item);
      if (region.w > 0.005 && region.h > 0.005) {
        result.add(region);
      }
    }
  }
  return result;
}

class FakeImageDetectorApp extends StatelessWidget {
  const FakeImageDetectorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TracaLens',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF070E1C),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF28C8F5),
          brightness: Brightness.dark,
        ),
      ),
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin {
  final ImagePicker _picker = ImagePicker();

  Uint8List? _selectedBytes;
  String? _selectedFileName;
  bool _isSelectedPdf = false;
  _AnalysisMode _selectedMode = _AnalysisMode.photo;

  bool _isAnalyzing = false;
  bool _isSlowResponse = false;

  late final AnimationController _scanController;
  Timer? _slowResponseTimer;
  String _apiUrl = _defaultAnalyzeUrl;

  @override
  void initState() {
    super.initState();
    _scanController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    );
    // Sunucu arayüzde gösterilmez; uygulama açılışında arka planda sessizce uyandırılır
    unawaited(_wakeUpServer());
  }

  @override
  void dispose() {
    _slowResponseTimer?.cancel();
    _scanController.dispose();
    super.dispose();
  }

  Future<void> _wakeUpServer() async {
    final targetUrl = _apiUrl;
    try {
      final healthUri = _buildHealthUri(targetUrl);
      await http.get(healthUri).timeout(const Duration(seconds: 90));
    } catch (_) {
      // Sessiz arka plan isteği; kullanıcıya teknik hata gösterilmez
    }
  }

  void _showAboutSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF0D1729),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: Color(0xFF1E2D45)),
      ),
      builder: (sheetContext) {
        return _InfoBottomSheet(
          onOpenDeveloperSettings: () async {
            Navigator.of(sheetContext).pop();
            final updatedUrl = await showDialog<String>(
              context: context,
              builder: (_) => _ServerSettingsDialog(currentUrl: _apiUrl),
            );
            if (updatedUrl == null || !mounted) return;
            setState(() => _apiUrl = updatedUrl);
            unawaited(_wakeUpServer());
            _showToast(
              'Bağlantı adresi güncellendi.',
              backgroundColor: const Color(0xFF065F46),
            );
          },
        );
      },
    );
  }

  void _showTechInfo(String title, String description) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF0F1B30),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: Color(0xFF233552)),
        ),
        title: Row(
          children: [
            const Icon(Icons.auto_awesome_rounded,
                color: Color(0xFF28C8F5), size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        content: Text(
          description,
          style: const TextStyle(
            color: Color(0xFFCBD5E1),
            fontSize: 14,
            height: 1.5,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text(
              'Tamam',
              style: TextStyle(color: Color(0xFF28C8F5)),
            ),
          ),
        ],
      ),
    );
  }

  void _showToast(
    String message, {
    Color backgroundColor = const Color(0xFF1E293B),
  }) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: backgroundColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        content: Text(
          message,
          style: const TextStyle(color: Colors.white, fontSize: 13.5),
        ),
      ),
    );
  }

  Future<void> _pickImage(ImageSource source) async {
    try {
      final XFile? image = await _picker.pickImage(source: source);
      if (image == null) return;
      final bytes = await image.readAsBytes();
      if (bytes.length > _maxUploadBytes) {
        _showToast(
          'Fotoğraf boyutu 20 MB sınırını aşıyor. Daha küçük bir dosya seçin.',
          backgroundColor: const Color(0xFF7F1D1D),
        );
        return;
      }
      if (!mounted) return;
      setState(() {
        _selectedBytes = bytes;
        _selectedFileName = image.name.isNotEmpty ? image.name : 'photo.jpg';
        _isSelectedPdf = false;
      });
    } catch (_) {
      final text = source == ImageSource.camera
          ? 'Kamera açılamadı. Kamera iznini kontrol edin veya galeriden bir fotoğraf seçin.'
          : 'Fotoğraf seçilemedi. Lütfen tekrar deneyin.';
      _showToast(text, backgroundColor: const Color(0xFF7F1D1D));
    }
  }

  Future<void> _pickPdfDocument() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['pdf'],
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;

      final picked = result.files.single;
      if (picked.size > _maxUploadBytes) {
        _showToast(
          'PDF dosyası 20 MB sınırını aşıyor. Daha küçük bir belge seçin.',
          backgroundColor: const Color(0xFF7F1D1D),
        );
        return;
      }

      final bytes = picked.bytes;
      if (bytes == null || bytes.isEmpty) {
        _showToast(
          'PDF dosyası okunamadı. Dosyanın cihazınızda kayıtlı olduğundan emin olun.',
          backgroundColor: const Color(0xFF7F1D1D),
        );
        return;
      }

      if (bytes.length > _maxUploadBytes) {
        _showToast(
          'PDF dosyası 20 MB sınırını aşıyor. Daha küçük bir belge seçin.',
          backgroundColor: const Color(0xFF7F1D1D),
        );
        return;
      }

      final rawName =
          picked.name.trim().isNotEmpty ? picked.name.trim() : 'belge.pdf';
      final safeName =
          rawName.toLowerCase().endsWith('.pdf') ? rawName : '$rawName.pdf';

      if (!mounted) return;
      setState(() {
        _selectedBytes = bytes;
        _selectedFileName = safeName;
        _isSelectedPdf = true;
        _selectedMode = _AnalysisMode.document;
      });
    } catch (_) {
      _showToast(
        'PDF seçilemedi. Lütfen tekrar deneyin.',
        backgroundColor: const Color(0xFF7F1D1D),
      );
    }
  }

  void _clearSelectedFile() {
    setState(() {
      _selectedBytes = null;
      _selectedFileName = null;
      _isSelectedPdf = false;
    });
  }

  Future<void> _analyzeSelectedFile() async {
    if (_selectedBytes == null) return;

    final Uint8List currentBytes = _selectedBytes!;
    final bool currentIsPdf = _isSelectedPdf;
    final String currentName =
        _selectedFileName ?? (currentIsPdf ? 'belge.pdf' : 'upload.jpg');
    final String modeParam =
        currentIsPdf ? 'document' : _modeToApiValue(_selectedMode);

    _slowResponseTimer?.cancel();
    setState(() {
      _isAnalyzing = true;
      _isSlowResponse = false;
    });
    _scanController.repeat(reverse: true);
    _slowResponseTimer = Timer(const Duration(seconds: 12), () {
      if (mounted && _isAnalyzing) {
        setState(() => _isSlowResponse = true);
      }
    });

    try {
      final request = http.MultipartRequest('POST', Uri.parse(_apiUrl));
      request.fields['mode'] = modeParam;
      request.files.add(
        http.MultipartFile.fromBytes(
          'file',
          currentBytes,
          filename: currentName,
        ),
      );

      final streamedResponse =
          await request.send().timeout(const Duration(seconds: 120));
      final response = await http.Response.fromStream(streamedResponse)
          .timeout(const Duration(seconds: 60));

      if (!mounted) return;

      if (response.statusCode == 200) {
        final data =
            jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
        final String fileType =
            (data['file_type'] as String?) ?? (currentIsPdf ? 'pdf' : 'image');
        final bool resultIsPdf = fileType == 'pdf';
        final bool isManipulated = data['is_manipulated'] == true;
        final String riskLevel =
            (data['risk_level'] as String?) ?? (isManipulated ? 'high' : 'low');
        final double confidence =
            (_toDouble(data['confidence']) ?? 0.0).clamp(0.0, 1.0);
        final String rawSummary =
            (data['summary'] as String?) ?? 'Ön inceleme tamamlandı.';
        final String? heatmapB64 = data['heatmap_base64'] as String?;
        final Uint8List? heatmapBytes =
            (heatmapB64 != null && heatmapB64.isNotEmpty)
                ? base64Decode(heatmapB64)
                : null;
        final pdfInfoRaw = data['pdf_info'];
        final Map<String, dynamic>? pdfInfo = pdfInfoRaw is Map<String, dynamic>
            ? pdfInfoRaw
            : (pdfInfoRaw is Map
                ? pdfInfoRaw.map((k, v) => MapEntry(k.toString(), v))
                : null);

        _stopAnalyzing();

        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (context) => ResultScreen(
              fileName: currentName,
              isPdf: resultIsPdf,
              originalImageBytes: resultIsPdf ? null : currentBytes,
              detectedMode: (data['detected_mode'] as String?) ?? modeParam,
              sha256: (data['sha256'] as String?) ?? '',
              isManipulated: isManipulated,
              riskLevel: riskLevel,
              riskReasons: _toStringList(data['risk_reasons']),
              confidence: confidence,
              rawSummary: rawSummary,
              heatmapBytes: heatmapBytes,
              elaScore: _toDouble(data['ela_score']),
              aiScore: _toDouble(data['ai_score']),
              dlAiScore: _toDouble(data['dl_ai_score']),
              fftScore: _toDouble(data['fft_score']),
              elaHotspotDetected: data['ela_hotspot_detected'] == true,
              copyMoveDetected: data['copy_move_detected'] == true,
              copyMoveMatches: _toInt(data['copy_move_matches']) ?? 0,
              suspiciousRegions: _parseRegions(data['suspicious_regions']),
              editingSoftwareDetected: data['editing_software_detected'] == true,
              editingSoftwareName:
                  (data['editing_software_name'] as String?) ?? '',
              editingSoftwareCategory:
                  (data['editing_software_category'] as String?) ?? '',
              exifSoftware: (data['exif_software'] as String?) ?? '',
              cameraExifDetected: data['camera_exif_detected'] == true,
              metadataAiDetected: data['metadata_ai_detected'] == true,
              metadataReason: (data['metadata_reason'] as String?) ?? '',
              socialMediaDetected: data['social_media_detected'] == true,
              pdfInfo: pdfInfo,
            ),
          ),
        );
      } else {
        _stopAnalyzing();
        if (response.statusCode == 413) {
          _showToast(
            'Dosya boyutu çok büyük. Lütfen 20 MB altı bir dosya seçin.',
            backgroundColor: const Color(0xFF7F1D1D),
          );
        } else if (response.statusCode == 400) {
          _showToast(
            'Bu dosya okunamadı. Lütfen geçerli bir görsel (JPG/PNG) veya PDF seçin.',
            backgroundColor: const Color(0xFF7F1D1D),
          );
        } else if (response.statusCode == 502 ||
            response.statusCode == 503 ||
            response.statusCode == 504) {
          _showToast(
            'Analiz servisi şu an hazırlanıyor veya yoğun. Birkaç saniye bekleyip tekrar deneyin.',
            backgroundColor: const Color(0xFF92400E),
          );
        } else {
          _showToast(
            'Analiz sırasında bir sorun oluştu. Lütfen biraz sonra tekrar deneyin.',
            backgroundColor: const Color(0xFF7F1D1D),
          );
        }
      }
    } on TimeoutException {
      if (!mounted) return;
      _stopAnalyzing();
      _showToast(
        'İşlem normalden uzun sürdü. Lütfen birkaç saniye sonra tekrar deneyin.',
        backgroundColor: const Color(0xFF92400E),
      );
    } catch (_) {
      if (!mounted) return;
      _stopAnalyzing();
      _showToast(
        'Analiz yapılamadı. Lütfen internet bağlantınızı kontrol edip tekrar deneyin.',
        backgroundColor: const Color(0xFF7F1D1D),
      );
    }
  }

  void _stopAnalyzing() {
    _slowResponseTimer?.cancel();
    _scanController.stop();
    _scanController.reset();
    setState(() {
      _isAnalyzing = false;
      _isSlowResponse = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFF060C18),
              Color(0xFF0A1426),
              Color(0xFF0B172B),
            ],
          ),
        ),
        child: SafeArea(
          child: Column(
            children: [
              // Üst Başlık
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 14, 8),
                child: Row(
                  children: [
                    const _TracaLensLogo(size: 40),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'TracaLens',
                            style: TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.2,
                              color: Colors.white,
                              height: 1.1,
                            ),
                          ),
                          SizedBox(height: 2),
                          Text(
                            'Görsel Manipülasyon Tespit Sistemi',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: Color(0xFFA0AEC0),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_selectedBytes != null && !_isAnalyzing)
                      IconButton(
                        tooltip: 'Ana Ekrana Dön',
                        onPressed: _clearSelectedFile,
                        icon: const Icon(
                          Icons.close_rounded,
                          color: Color(0xFF94A3B8),
                          size: 24,
                        ),
                      ),
                    IconButton(
                      tooltip: 'Uygulama Bilgileri',
                      onPressed: _showAboutSheet,
                      icon: const Icon(
                        Icons.settings_outlined,
                        color: Color(0xFFD1DBE8),
                        size: 25,
                      ),
                    ),
                  ],
                ),
              ),

              // Ana İçerik
              Expanded(
                child: _selectedBytes == null
                    ? _buildLandingContent()
                    : _buildSelectedFileContent(),
              ),

              // Alt Sabit Güvenlik Şeridi
              Container(
                width: double.infinity,
                decoration: const BoxDecoration(
                  color: Color(0xFF0A1322),
                  border: Border(
                    top: BorderSide(color: Color(0xFF1A2840), width: 1),
                  ),
                ),
                padding:
                    const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
                child: const Text(
                  'TracaLens • Yapay Zeka Destekli Güvenlik',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Color(0xFF94A3B8),
                    letterSpacing: 0.2,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildModeSelector() {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xFF0D1729),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF21324D)),
      ),
      child: Row(
        children: [
          _buildModePill(
            mode: _AnalysisMode.photo,
            icon: Icons.photo_outlined,
            label: 'Fotoğraf',
          ),
          _buildModePill(
            mode: _AnalysisMode.document,
            icon: Icons.description_outlined,
            label: 'Belge / PDF',
          ),
          _buildModePill(
            mode: _AnalysisMode.screenshot,
            icon: Icons.screenshot_outlined,
            label: 'Ekran Gör.',
          ),
        ],
      ),
    );
  }

  Widget _buildModePill({
    required _AnalysisMode mode,
    required IconData icon,
    required String label,
  }) {
    final bool active = _selectedMode == mode;
    return Expanded(
      child: GestureDetector(
        onTap:
            _isAnalyzing ? null : () => setState(() => _selectedMode = mode),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 6),
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF1EC4F8).withValues(alpha: 0.18)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: active
                  ? const Color(0xFF33D4FF).withValues(alpha: 0.7)
                  : Colors.transparent,
            ),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 16,
                  color: active
                      ? const Color(0xFF33D4FF)
                      : const Color(0xFF94A3B8),
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: active ? Colors.white : const Color(0xFF94A3B8),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLandingContent() {
    final bool docMode = _selectedMode == _AnalysisMode.document;

    return LayoutBuilder(
      builder: (context, constraints) {
        final double heroSize =
            (constraints.maxHeight * 0.25).clamp(130.0, 195.0);

        return SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Column(
                  children: [
                    _LensHeroGraphic(size: heroSize),
                    const SizedBox(height: 6),
                    const Text(
                      'Görsel Analizi Başlat',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                        color: Colors.white,
                        letterSpacing: 0.2,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10),
                      child: Text(
                        'Fotoğraf, dekont, PDF belge veya ekran görüntüsündeki oynama izlerini kontrol edin.',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 13.8,
                          height: 1.38,
                          color: Color(0xFF94A3B8),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    _buildModeSelector(),
                  ],
                ),

                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: docMode
                      ? Column(
                          children: [
                            // Belge / PDF Modu Ana Butonu
                            _buildPrimaryActionCard(
                              icon: Icons.picture_as_pdf_rounded,
                              title: 'PDF Belge Seç',
                              subtitle: 'Dekont, fatura veya sözleşme (PDF)',
                              onTap: _pickPdfDocument,
                            ),
                            const SizedBox(height: 12),
                            // Kağıt belge fotoğrafı veya dekont ekran görüntüsü için
                            Row(
                              children: [
                                Expanded(
                                  child: _buildCompactSourceButton(
                                    icon: Icons.add_photo_alternate_outlined,
                                    label: 'Galeriden Seç',
                                    onTap: () =>
                                        _pickImage(ImageSource.gallery),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: _buildCompactSourceButton(
                                    icon: Icons.camera_alt_outlined,
                                    label: 'Kameradan Çek',
                                    onTap: () =>
                                        _pickImage(ImageSource.camera),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        )
                      : Column(
                          children: [
                            _buildPrimaryActionCard(
                              icon: Icons.add_photo_alternate_outlined,
                              title: 'Galeriden Seç',
                              subtitle:
                                  _selectedMode == _AnalysisMode.screenshot
                                      ? 'Ekran görüntülerini cihazınızdan seçin'
                                      : 'Cihazınızdaki fotoğraflardan analiz edin',
                              onTap: () => _pickImage(ImageSource.gallery),
                            ),
                            const SizedBox(height: 12),
                            Material(
                              color: const Color(0xFF101B2E),
                              borderRadius: BorderRadius.circular(20),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(20),
                                onTap: () => _pickImage(ImageSource.camera),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 22,
                                    vertical: 18,
                                  ),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                      color: const Color(0xFF2B3E59),
                                      width: 1.3,
                                    ),
                                  ),
                                  child: const Row(
                                    children: [
                                      Icon(
                                        Icons.camera_alt_outlined,
                                        color: Color(0xFF33D4FF),
                                        size: 34,
                                      ),
                                      SizedBox(width: 18),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              'Kameradan Çek',
                                              style: TextStyle(
                                                fontSize: 19,
                                                fontWeight: FontWeight.w800,
                                                color: Colors.white,
                                              ),
                                            ),
                                            SizedBox(height: 2),
                                            Text(
                                              'Anlık fotoğraf çekerek hemen test edin',
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                color: Color(0xFF94A3B8),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                ),

                // Analiz Teknolojileri Bölümü
                Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Analiz Teknolojileri',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            flex: 10,
                            child: _TechChip(
                              icon: Icons.show_chart_rounded,
                              label: 'ELA Analizi',
                              onTap: () => _showTechInfo(
                                'ELA Analizi',
                                'Fotoğrafın farklı bölgelerindeki sıkıştırma farklarını karşılaştırır. Sonradan eklenen, kesilip yapıştırılan veya düzenlenmiş alanları kutular ve renk haritasıyla gösterir.',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 13,
                            child: _TechChip(
                              icon: Icons.hub_outlined,
                              label: 'EfficientNet-B0',
                              onTap: () => _showTechInfo(
                                'EfficientNet-B0',
                                'Binlerce gerçek ve düzenlenmiş/yapay zekâ görseliyle eğitilmiş derin öğrenme modelidir. Görselin yapısını inceleyerek oynama veya yapay zekâ üretimi izlerini tahmin eder.',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 11,
                            child: _TechChip(
                              icon: Icons.check_circle_outline_rounded,
                              label: 'Piksel Tespiti',
                              onTap: () => _showTechInfo(
                                'Piksel Tespiti',
                                'Kopyala-yapıştır (klon) izlerini, doku düzenini, kullanılan düzenleme programlarını (Photoshop, Canva vb.) ve PDF belgelerinde tarih/katman/imza tutarsızlıklarını denetler.',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildPrimaryActionCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Ink(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF33D4FF), Color(0xFF1EC4F8)],
            ),
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF28C8F5).withValues(alpha: 0.28),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            children: [
              Icon(icon, color: const Color(0xFF041322), size: 36),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF041322),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: Color(0xFF0A2E44),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSelectedFileContent() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!_isSelectedPdf) ...[
            _buildModeSelector(),
            const SizedBox(height: 12),
          ],

          // Önizleme Alanı (PDF kartı veya Fotoğraf + tarama animasyonu)
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF0E182B),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(
                  color: _isAnalyzing
                      ? const Color(0xFF33D4FF).withValues(alpha: 0.65)
                      : const Color(0xFF233552),
                  width: 1.5,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.35),
                    blurRadius: 18,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(20),
                child: _isSelectedPdf
                    ? _buildPdfPreviewCard()
                    : _buildImagePreviewWithScanner(),
              ),
            ),
          ),
          const SizedBox(height: 14),

          // Dosya değiştirme butonları
          Row(
            children: _isSelectedPdf
                ? [
                    Expanded(
                      child: _buildCompactSourceButton(
                        icon: Icons.picture_as_pdf_outlined,
                        label: 'Farklı PDF Seç',
                        onTap: _isAnalyzing ? null : _pickPdfDocument,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _buildCompactSourceButton(
                        icon: Icons.photo_library_outlined,
                        label: 'Görsel Seç',
                        onTap: _isAnalyzing
                            ? null
                            : () => _pickImage(ImageSource.gallery),
                      ),
                    ),
                  ]
                : [
                    Expanded(
                      child: _buildCompactSourceButton(
                        icon: Icons.photo_library_outlined,
                        label: 'Galeri',
                        onTap: _isAnalyzing
                            ? null
                            : () => _pickImage(ImageSource.gallery),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildCompactSourceButton(
                        icon: Icons.camera_alt_outlined,
                        label: 'Kamera',
                        onTap: _isAnalyzing
                            ? null
                            : () => _pickImage(ImageSource.camera),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildCompactSourceButton(
                        icon: Icons.picture_as_pdf_outlined,
                        label: 'PDF',
                        onTap: _isAnalyzing ? null : _pickPdfDocument,
                      ),
                    ),
                  ],
          ),
          const SizedBox(height: 12),

          // Analiz Et Butonu
          Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(18),
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: _isAnalyzing ? null : _analyzeSelectedFile,
              child: Ink(
                height: 58,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  gradient: _isAnalyzing
                      ? const LinearGradient(
                          colors: [Color(0xFF1E2D45), Color(0xFF152236)],
                        )
                      : const LinearGradient(
                          colors: [Color(0xFF33D4FF), Color(0xFF1EC4F8)],
                        ),
                  boxShadow: _isAnalyzing
                      ? []
                      : [
                          BoxShadow(
                            color:
                                const Color(0xFF28C8F5).withValues(alpha: 0.32),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ],
                ),
                child: Center(
                  child: _isAnalyzing
                      ? Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.3,
                                color: Color(0xFF33D4FF),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Flexible(
                              child: Text(
                                _isSlowResponse
                                    ? 'Sistem hazırlanıyor, lütfen bekleyin...'
                                    : (_isSelectedPdf
                                        ? 'Belge inceleniyor...'
                                        : 'Fotoğraf inceleniyor...'),
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ],
                        )
                      : Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              _isSelectedPdf
                                  ? Icons.policy_outlined
                                  : Icons.document_scanner_rounded,
                              color: const Color(0xFF041322),
                              size: 22,
                            ),
                            const SizedBox(width: 10),
                            Text(
                              _isSelectedPdf
                                  ? 'Belgeyi Analiz Et'
                                  : 'Analiz Et',
                              style: const TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w800,
                                color: Color(0xFF041322),
                              ),
                            ),
                          ],
                        ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPdfPreviewCard() {
    final sizeText =
        _selectedBytes != null ? _formatBytes(_selectedBytes!.length) : '';
    return Stack(
      fit: StackFit.expand,
      children: [
        Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.all(22),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFF33D4FF).withValues(alpha: 0.12),
                    border: Border.all(
                      color: const Color(0xFF33D4FF).withValues(alpha: 0.4),
                      width: 1.5,
                    ),
                  ),
                  child: const Icon(
                    Icons.picture_as_pdf_rounded,
                    size: 56,
                    color: Color(0xFF33D4FF),
                  ),
                ),
                const SizedBox(height: 18),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1E3A5F),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Text(
                    'PDF Belge Analizi',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF7DD3FC),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  _selectedFileName ?? 'belge.pdf',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  sizeText,
                  style: const TextStyle(
                    fontSize: 13.5,
                    color: Color(0xFF94A3B8),
                  ),
                ),
                const SizedBox(height: 18),
                const Text(
                  'Belgeyi oluşturan yazılım, sonradan eklenen kayıt katmanları, tarih uyumu, dijital imza yapısı ve gömülü görsel izleri kontrol edilecek.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: Color(0xFFCBD5E1),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_isAnalyzing) _buildScanLine(),
      ],
    );
  }

  Widget _buildImagePreviewWithScanner() {
    return Stack(
      fit: StackFit.expand,
      children: [
        Image.memory(_selectedBytes!, fit: BoxFit.contain),
        if (_isAnalyzing) _buildScanLine(),
      ],
    );
  }

  Widget _buildScanLine() {
    return LayoutBuilder(
      builder: (context, constraints) {
        return AnimatedBuilder(
          animation: _scanController,
          builder: (context, child) {
            return Positioned(
              top: _scanController.value * (constraints.maxHeight - 4),
              left: 0,
              right: 0,
              child: Container(
                height: 4,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [
                      Colors.transparent,
                      Color(0xFF33D4FF),
                      Colors.white,
                      Color(0xFF33D4FF),
                      Colors.transparent,
                    ],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF33D4FF).withValues(alpha: 0.85),
                      blurRadius: 16,
                      spreadRadius: 3,
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildCompactSourceButton({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
  }) {
    return Material(
      color: const Color(0xFF101B2E),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFF2B3E59)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: const Color(0xFF33D4FF), size: 18),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ----------------- ÖZEL TRACALENS LOGO VE MERCEK ÇİZİMİ -----------------

class _TracaLensLogo extends StatelessWidget {
  final double size;

  const _TracaLensLogo({required this.size});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _TracaLensLogoPainter()),
    );
  }
}

class _TracaLensLogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    final Offset c = Offset(w / 2, h / 2);

    final bracketPaint = Paint()
      ..color = const Color(0xFF33D4FF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final double m = w * 0.08;
    final double len = w * 0.24;

    final path = Path()
      ..moveTo(m, m + len)
      ..lineTo(m, m)
      ..lineTo(m + len, m)
      ..moveTo(w - m - len, m)
      ..lineTo(w - m, m)
      ..lineTo(w - m, m + len)
      ..moveTo(m, h - m - len)
      ..lineTo(m, h - m)
      ..lineTo(m + len, h - m)
      ..moveTo(w - m - len, h - m)
      ..lineTo(w - m, h - m)
      ..lineTo(w - m, h - m - len);
    canvas.drawPath(path, bracketPaint);

    canvas.drawCircle(
      c,
      w * 0.24,
      Paint()
        ..color = const Color(0xFF33D4FF)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2,
    );
    canvas.drawCircle(
      c,
      w * 0.14,
      Paint()..color = const Color(0xFF1EC4F8).withValues(alpha: 0.28),
    );
    canvas.drawCircle(
      c,
      w * 0.085,
      Paint()..color = const Color(0xFF67E8F9),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _LensHeroGraphic extends StatelessWidget {
  final double size;

  const _LensHeroGraphic({required this.size});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: size,
      child: CustomPaint(painter: _LensHeroPainter()),
    );
  }
}

class _LensHeroPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final Offset center = Offset(size.width / 2, size.height / 2);
    final double r = size.height * 0.37;

    final auraPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          const Color(0xFF28C8F5).withValues(alpha: 0.24),
          const Color(0xFF0EA5E9).withValues(alpha: 0.08),
          Colors.transparent,
        ],
        stops: const [0.0, 0.55, 1.0],
      ).createShader(Rect.fromCircle(center: center, radius: r * 2.1));
    canvas.drawCircle(center, r * 2.1, auraPaint);

    final double gridHalf = r * 1.48;
    final gridPaint = Paint()
      ..color = const Color(0xFF33D4FF).withValues(alpha: 0.09)
      ..strokeWidth = 0.8;
    const int steps = 8;
    for (int i = 0; i <= steps; i++) {
      final double offset = -gridHalf + (2 * gridHalf * i / steps);
      canvas.drawLine(
        Offset(center.dx + offset, center.dy - gridHalf * 0.78),
        Offset(center.dx + offset, center.dy + gridHalf * 0.78),
        gridPaint,
      );
      final double yOffset =
          -gridHalf * 0.78 + (2 * gridHalf * 0.78 * i / steps);
      canvas.drawLine(
        Offset(center.dx - gridHalf, center.dy + yOffset),
        Offset(center.dx + gridHalf, center.dy + yOffset),
        gridPaint,
      );
    }

    final circuitPaint = Paint()
      ..color = const Color(0xFF33D4FF).withValues(alpha: 0.32)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final dotPaint = Paint()
      ..color = const Color(0xFF33D4FF).withValues(alpha: 0.55)
      ..style = PaintingStyle.fill;

    final leftPath = Path()
      ..moveTo(center.dx - r * 1.15, center.dy + r * 0.08)
      ..lineTo(center.dx - r * 1.45, center.dy + r * 0.08)
      ..lineTo(center.dx - r * 1.85, center.dy + r * 0.42);
    canvas.drawPath(leftPath, circuitPaint);
    canvas.drawCircle(
        Offset(center.dx - r * 1.85, center.dy + r * 0.42), 2.5, dotPaint);

    final rightPath = Path()
      ..moveTo(center.dx + r * 1.12, center.dy - r * 0.16)
      ..lineTo(center.dx + r * 1.48, center.dy - r * 0.16)
      ..lineTo(center.dx + r * 1.72, center.dy - r * 0.42);
    canvas.drawPath(rightPath, circuitPaint);
    canvas.drawCircle(
        Offset(center.dx + r * 1.72, center.dy - r * 0.42), 2.5, dotPaint);

    final bottomRightPath = Path()
      ..moveTo(center.dx + r * 1.10, center.dy + r * 0.16)
      ..lineTo(center.dx + r * 1.56, center.dy + r * 0.16)
      ..lineTo(center.dx + r * 1.86, center.dy + r * 0.36);
    canvas.drawPath(bottomRightPath, circuitPaint);
    canvas.drawCircle(
        Offset(center.dx + r * 1.86, center.dy + r * 0.36), 2.5, dotPaint);

    final bodyPaint = Paint()
      ..shader = const RadialGradient(
        colors: [
          Color(0xFF1F2B40),
          Color(0xFF0C1424),
          Color(0xFF060B15),
        ],
        stops: [0.62, 0.88, 1.0],
      ).createShader(Rect.fromCircle(center: center, radius: r * 1.03));
    canvas.drawCircle(center, r * 1.03, bodyPaint);

    canvas.drawCircle(
      center,
      r * 1.05,
      Paint()
        ..color = const Color(0xFF33D4FF).withValues(alpha: 0.55)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
    );
    canvas.drawCircle(
      center,
      r * 1.05,
      Paint()
        ..color = const Color(0xFF67E8F9).withValues(alpha: 0.75)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );

    final ringRadii = [0.89, 0.78, 0.66, 0.56];
    for (int i = 0; i < ringRadii.length; i++) {
      canvas.drawCircle(
        center,
        r * ringRadii[i],
        Paint()
          ..color = (i == 2
              ? const Color(0xFF33D4FF).withValues(alpha: 0.28)
              : const Color(0xFF334155).withValues(alpha: 0.45))
          ..style = PaintingStyle.stroke
          ..strokeWidth = i == 0 ? 1.8 : 1.1,
      );
    }

    final glassPaint = Paint()
      ..shader = const RadialGradient(
        center: Alignment(-0.22, -0.25),
        radius: 0.9,
        colors: [
          Color(0xFF1A4366),
          Color(0xFF0A1629),
          Color(0xFF040812),
        ],
        stops: [0.0, 0.55, 1.0],
      ).createShader(Rect.fromCircle(center: center, radius: r * 0.55));
    canvas.drawCircle(center, r * 0.55, glassPaint);

    canvas.drawCircle(
      Offset(center.dx - r * 0.16, center.dy - r * 0.16),
      r * 0.18,
      Paint()
        ..color = const Color(0xFF38BDF8).withValues(alpha: 0.26)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.drawCircle(
      Offset(center.dx + r * 0.18, center.dy + r * 0.20),
      r * 0.15,
      Paint()
        ..color = const Color(0xFF818CF8).withValues(alpha: 0.22)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: r * 0.44),
      -math.pi * 0.85,
      math.pi * 0.35,
      false,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.32)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round,
    );

    final crossGlow = Paint()
      ..color = const Color(0xFF28C8F5).withValues(alpha: 0.55)
      ..strokeWidth = 3.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
    final crossLine = Paint()
      ..color = const Color(0xFF67E8F9).withValues(alpha: 0.9)
      ..strokeWidth = 1.4;

    final double ext = r * 1.28;
    canvas.drawLine(Offset(center.dx - ext, center.dy),
        Offset(center.dx + ext, center.dy), crossGlow);
    canvas.drawLine(Offset(center.dx, center.dy - ext),
        Offset(center.dx, center.dy + ext), crossGlow);
    canvas.drawLine(Offset(center.dx - ext, center.dy),
        Offset(center.dx + ext, center.dy), crossLine);
    canvas.drawLine(Offset(center.dx, center.dy - ext),
        Offset(center.dx, center.dy + ext), crossLine);

    final tickPaint = Paint()
      ..color = const Color(0xFF67E8F9).withValues(alpha: 0.7)
      ..strokeWidth = 1.1;
    for (final factor in [-0.72, -0.58, -0.44, 0.44, 0.58, 0.72]) {
      final double tx = center.dx + r * factor;
      canvas.drawLine(
        Offset(tx, center.dy - 4.5),
        Offset(tx, center.dy + 4.5),
        tickPaint,
      );
    }

    _drawBrackets(canvas, center, r * 1.12, r * 0.34,
        const Color(0xFF33D4FF), 2.4);
    _drawBrackets(canvas, center, r * 0.34, r * 0.13,
        const Color(0xFF7DD3FC).withValues(alpha: 0.9), 1.8);

    final plusPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.95)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(center.dx - 4, center.dy),
        Offset(center.dx + 4, center.dy), plusPaint);
    canvas.drawLine(Offset(center.dx, center.dy - 4),
        Offset(center.dx, center.dy + 4), plusPaint);
  }

  void _drawBrackets(
    Canvas canvas,
    Offset center,
    double half,
    double len,
    Color color,
    double strokeWidth,
  ) {
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final double l = center.dx - half;
    final double r = center.dx + half;
    final double t = center.dy - half;
    final double b = center.dy + half;

    final path = Path()
      ..moveTo(l, t + len)
      ..lineTo(l, t)
      ..lineTo(l + len, t)
      ..moveTo(r - len, t)
      ..lineTo(r, t)
      ..lineTo(r, t + len)
      ..moveTo(l, b - len)
      ..lineTo(l, b)
      ..lineTo(l + len, b)
      ..moveTo(r - len, b)
      ..lineTo(r, b)
      ..lineTo(r, b - len);

    canvas.drawPath(path, p);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _TechChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _TechChip({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF0E1A2D),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: const Color(0xFF283B57),
              width: 1.1,
            ),
          ),
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, color: const Color(0xFF33D4FF), size: 15),
                  const SizedBox(width: 5),
                  Text(
                    label,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: Color(0xFFD5DFEC),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ----------------- UYGULAMA BİLGİ PENCERESİ -----------------

class _InfoBottomSheet extends StatelessWidget {
  final VoidCallback onOpenDeveloperSettings;

  const _InfoBottomSheet({required this.onOpenDeveloperSettings});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 14, 22, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0xFF334155),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
            const SizedBox(height: 18),
            const Row(
              children: [
                _TracaLensLogo(size: 32),
                SizedBox(width: 12),
                Text(
                  'TracaLens Hakkında',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              'TracaLens, fotoğraflarda ve PDF belgelerde montaj, kopyala-yapıştır, sonradan düzenleme veya yapay zekâ üretimi izlerini tespit etmeye yardımcı olan bir ön inceleme uygulamasıdır.',
              style: TextStyle(
                fontSize: 13.5,
                height: 1.5,
                color: Color(0xFFCBD5E1),
              ),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF132238),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFF233552)),
              ),
              child: const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.lock_outline_rounded,
                          color: Color(0xFF33D4FF), size: 18),
                      SizedBox(width: 8),
                      Text(
                        'Gizlilik ve Kullanım',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                  SizedBox(height: 6),
                  Text(
                    'Seçtiğiniz görsel veya PDF belgeler yalnızca analiz amacıyla şifreli bağlantı üzerinden incelenir. Sonuçlar kesin adli kanıt niteliği taşımaz; ön inceleme ve farkındalık amaçlıdır.',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.45,
                      color: Color(0xFF94A3B8),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Center(
              // Geliştiriciye özel gizli bağlantı ayarı için sürüm yazısına uzun basılabilir
              child: GestureDetector(
                onLongPress: onOpenDeveloperSettings,
                child: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 4, horizontal: 10),
                  child: Text(
                    'Sürüm 1.1 • TracaLens',
                    style: TextStyle(
                      fontSize: 12,
                      color: Color(0xFF64748B),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ----------------- GİZLİ GELİŞTİRİCİ AYAR PENCERESİ -----------------

class _ServerSettingsDialog extends StatefulWidget {
  final String currentUrl;

  const _ServerSettingsDialog({required this.currentUrl});

  @override
  State<_ServerSettingsDialog> createState() => _ServerSettingsDialogState();
}

class _ServerSettingsDialogState extends State<_ServerSettingsDialog> {
  late final TextEditingController _controller;
  bool _isTesting = false;
  String? _statusMessage;
  bool _isSuccess = false;
  String? _inputError;

  @override
  void initState() {
    super.initState();
    final initial = widget.currentUrl.replaceFirst(RegExp(r'/analyze$'), '');
    _controller = TextEditingController(text: initial);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _testConnection() async {
    final normalized = _normalizeAnalyzeUrl(_controller.text);
    if (normalized == null) {
      setState(() {
        _inputError = 'Geçerli bir URL veya IP adresi girin';
        _statusMessage = null;
      });
      return;
    }

    setState(() {
      _inputError = null;
      _isTesting = true;
      _statusMessage = null;
    });

    try {
      final healthUri = _buildHealthUri(normalized);
      final res =
          await http.get(healthUri).timeout(const Duration(seconds: 75));
      if (!mounted) return;
      setState(() {
        _isTesting = false;
        _isSuccess = res.statusCode == 200;
        _statusMessage = res.statusCode == 200
            ? 'Bağlantı başarılı!'
            : 'Hata kodu: ${res.statusCode}';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isTesting = false;
        _isSuccess = false;
        _statusMessage = 'Bağlantı kurulamadı.';
      });
    }
  }

  void _save() {
    final normalized = _normalizeAnalyzeUrl(_controller.text);
    if (normalized == null) {
      setState(() => _inputError = 'Geçerli bir URL veya IP adresi girin');
      return;
    }
    Navigator.of(context).pop(normalized);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF0F1B30),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: Color(0xFF233552)),
      ),
      title: const Row(
        children: [
          Icon(Icons.dns_rounded, color: Color(0xFF33D4FF), size: 22),
          SizedBox(width: 10),
          Text(
            'Geliştirici Bağlantı Ayarı',
            style: TextStyle(
              color: Colors.white,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _controller,
              keyboardType: TextInputType.url,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(color: Colors.white, fontSize: 13.5),
              decoration: InputDecoration(
                hintText: 'https://tracalens-api.onrender.com',
                hintStyle: const TextStyle(color: Color(0xFF64748B)),
                errorText: _inputError,
                filled: true,
                fillColor: const Color(0xFF16243B),
                prefixIcon: const Icon(Icons.lan_rounded,
                    color: Color(0xFF33D4FF), size: 20),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: Color(0xFF2B3E59)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: Color(0xFF2B3E59)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: Color(0xFF33D4FF)),
                ),
              ),
              onChanged: (_) {
                if (_inputError != null || _statusMessage != null) {
                  setState(() {
                    _inputError = null;
                    _statusMessage = null;
                  });
                }
              },
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _isTesting ? null : _testConnection,
              icon: _isTesting
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.wifi_tethering_rounded, size: 18),
              label:
                  Text(_isTesting ? 'Test ediliyor...' : 'Bağlantıyı Test Et'),
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF33D4FF),
                side: const BorderSide(color: Color(0xFF2B3E59)),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
            if (_statusMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                _statusMessage!,
                style: TextStyle(
                  fontSize: 12.5,
                  color: _isSuccess
                      ? const Color(0xFF6EE7B7)
                      : const Color(0xFFFCA5A5),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('İptal', style: TextStyle(color: Color(0xFF94A3B8))),
        ),
        ElevatedButton(
          onPressed: _save,
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF28C8F5),
            foregroundColor: const Color(0xFF041322),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          child: const Text(
            'Kaydet',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
        ),
      ],
    );
  }
}

// ----------------- SONUÇ VE SADE ÖN İNCELEME RAPORU -----------------

class ResultScreen extends StatefulWidget {
  final String fileName;
  final bool isPdf;
  final Uint8List? originalImageBytes;
  final String detectedMode;
  final String sha256;
  final bool isManipulated;
  final String riskLevel;
  final List<String> riskReasons;
  final double confidence;
  final String rawSummary;
  final Uint8List? heatmapBytes;
  final double? elaScore;
  final double? aiScore;
  final double? dlAiScore;
  final double? fftScore;
  final bool elaHotspotDetected;
  final bool copyMoveDetected;
  final int copyMoveMatches;
  final List<_SuspiciousRegion> suspiciousRegions;
  final bool editingSoftwareDetected;
  final String editingSoftwareName;
  final String editingSoftwareCategory;
  final String exifSoftware;
  final bool cameraExifDetected;
  final bool metadataAiDetected;
  final String metadataReason;
  final bool socialMediaDetected;
  final Map<String, dynamic>? pdfInfo;

  const ResultScreen({
    super.key,
    required this.fileName,
    required this.isPdf,
    this.originalImageBytes,
    required this.detectedMode,
    required this.sha256,
    required this.isManipulated,
    required this.riskLevel,
    required this.riskReasons,
    required this.confidence,
    required this.rawSummary,
    this.heatmapBytes,
    this.elaScore,
    this.aiScore,
    this.dlAiScore,
    this.fftScore,
    this.elaHotspotDetected = false,
    this.copyMoveDetected = false,
    this.copyMoveMatches = 0,
    this.suspiciousRegions = const [],
    this.editingSoftwareDetected = false,
    this.editingSoftwareName = '',
    this.editingSoftwareCategory = '',
    this.exifSoftware = '',
    this.cameraExifDetected = false,
    this.metadataAiDetected = false,
    this.metadataReason = '',
    this.socialMediaDetected = false,
    this.pdfInfo,
  });

  @override
  State<ResultScreen> createState() => _ResultScreenState();
}

class _ResultScreenState extends State<ResultScreen> {
  final TransformationController _zoomController = TransformationController();
  late _ViewerMode _viewerMode;
  double _comparePosition = 0.5;
  double? _imageAspectRatio;
  bool _isZoomed = false;

  @override
  void initState() {
    super.initState();
    if (widget.isPdf) {
      _viewerMode = _ViewerMode.heatmap;
    } else if (widget.suspiciousRegions.isNotEmpty) {
      _viewerMode = _ViewerMode.regions;
    } else if (widget.heatmapBytes != null) {
      _viewerMode = _ViewerMode.compare;
    } else {
      _viewerMode = _ViewerMode.original;
    }

    if (widget.originalImageBytes != null) {
      unawaited(_decodeAspectRatio(widget.originalImageBytes!));
    }
  }

  @override
  void dispose() {
    _zoomController.dispose();
    super.dispose();
  }

  Future<void> _decodeAspectRatio(Uint8List bytes) async {
    try {
      final ui.Image decoded = await decodeImageFromList(bytes);
      final double ratio =
          decoded.height > 0 ? decoded.width / decoded.height : 1.0;
      decoded.dispose();
      if (!mounted) return;
      setState(() => _imageAspectRatio = ratio);
    } catch (_) {
      // Varsayılan contain görünümünde kalınır
    }
  }

  void _resetZoom() {
    _zoomController.value = Matrix4.identity();
    if (mounted) setState(() => _isZoomed = false);
  }

  void _switchViewerMode(_ViewerMode mode) {
    if (_viewerMode == mode) return;
    _zoomController.value = Matrix4.identity();
    setState(() {
      _viewerMode = mode;
      _isZoomed = false;
    });
  }

  void _copySha256() {
    if (widget.sha256.isEmpty) return;
    Clipboard.setData(ClipboardData(text: widget.sha256));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: const Color(0xFF065F46),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        content: const Text(
          'Dosya parmak izi (SHA-256) kopyalandı.',
          style: TextStyle(color: Colors.white),
        ),
      ),
    );
  }

  void _copyReportSummary() {
    final now = DateTime.now();
    final String dateText =
        '${now.day.toString().padLeft(2, '0')}.${now.month.toString().padLeft(2, '0')}.${now.year} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

    String modeLabel = 'Fotoğraf';
    if (widget.isPdf || widget.detectedMode == 'document') {
      modeLabel = 'Belge / PDF';
    } else if (widget.detectedMode == 'screenshot') {
      modeLabel = 'Ekran Görüntüsü';
    }

    final buffer = StringBuffer()
      ..writeln('TracaLens Ön İnceleme Raporu')
      ..writeln('Tarih: $dateText')
      ..writeln('Dosya: ${widget.fileName}')
      ..writeln('Tür / Mod: ${widget.isPdf ? 'PDF Belge' : 'Görsel'} ($modeLabel)')
      ..writeln('Risk Seviyesi: ${_riskBadgeLabel()}')
      ..writeln('Sonuç: ${_headline()}')
      ..writeln(
        'Değerlendirme Güveni: %${(widget.confidence * 100).toStringAsFixed(0)}',
      );

    if (widget.riskReasons.isNotEmpty) {
      buffer.writeln('');
      buffer.writeln('Öne Çıkan Bulgular:');
      for (final reason in widget.riskReasons) {
        buffer.writeln('- $reason');
      }
    }

    if (widget.isPdf) {
      final info = widget.pdfInfo ?? const <String, dynamic>{};
      final String creator = info['creator']?.toString() ?? '';
      final String producer = info['producer']?.toString() ?? '';
      final String createDate = info['creation_date_display']?.toString() ?? '';
      final String modDate = info['mod_date_display']?.toString() ?? '';
      final int revisions = _toInt(info['logical_revisions']) ?? 1;
      final bool hasSig = info['has_digital_signature'] == true;
      final dynamic sigFull = info['signature_covers_whole_file'];

      buffer.writeln('');
      buffer.writeln('PDF Özeti:');
      if (creator.isNotEmpty) buffer.writeln('- Oluşturan: $creator');
      if (producer.isNotEmpty) buffer.writeln('- Üreten: $producer');
      if (createDate.isNotEmpty) buffer.writeln('- İlk Oluşturma: $createDate');
      if (modDate.isNotEmpty) buffer.writeln('- Son Değiştirme: $modDate');
      buffer.writeln('- Kayıt Katmanı: $revisions');
      buffer.writeln(
        '- Dijital İmza: ${hasSig ? (sigFull == false ? 'Var (imza sonrası ek veri)' : (sigFull == true ? 'Var (tüm dosyayı kapsıyor)' : 'Var')) : 'Yok'}',
      );
    } else {
      buffer.writeln('');
      buffer.writeln('Kontrol Özeti:');
      if (widget.elaScore != null) {
        buffer.writeln(
          '- ELA Montaj Skoru: %${(widget.elaScore! * 100).toStringAsFixed(1)}',
        );
      }
      if (widget.aiScore != null) {
        buffer.writeln(
          '- AI Skoru: %${(widget.aiScore! * 100).toStringAsFixed(1)}',
        );
      }
      buffer.writeln(
        '- Kopyala-Yapıştır (Klon): ${widget.copyMoveDetected ? 'Şüpheli (${widget.copyMoveMatches} eşleşme)' : 'Temiz'}',
      );
      if (widget.editingSoftwareDetected &&
          widget.editingSoftwareName.isNotEmpty) {
        buffer.writeln('- Düzenleme Yazılımı: ${widget.editingSoftwareName}');
      }
    }

    if (widget.sha256.isNotEmpty) {
      buffer.writeln('');
      buffer.writeln('SHA-256: ${widget.sha256}');
    }

    buffer.writeln('');
    buffer.writeln(
      'Not: Bu rapor kesin adli kanıt değildir; ön inceleme ve farkındalık amaçlıdır.',
    );

    Clipboard.setData(ClipboardData(text: buffer.toString()));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: const Color(0xFF065F46),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        content: const Text(
          'Özet rapor kopyalandı. WhatsApp veya Notlar\'a yapıştırabilirsiniz.',
          style: TextStyle(color: Colors.white),
        ),
      ),
    );
  }

  Widget _buildSafetyGuideCard() {
    final bool isHigh = widget.riskLevel == 'high' || widget.isManipulated;
    final bool isMedium = widget.riskLevel == 'medium';
    final Color guideColor = isHigh
        ? const Color(0xFFEF4444)
        : (isMedium ? const Color(0xFFF59E0B) : const Color(0xFF33D4FF));

    final List<String> tips;
    if (widget.isPdf || widget.detectedMode == 'document') {
      tips = [
        if (isHigh)
          'Bu belgeye göre ödeme yapmayın veya ürün/hizmet teslim etmeyin; önce resmî kaynaktan doğrulayın.',
        'Dekont veya havale belgesinde tutarı her zaman kendi banka uygulamanızın hesap hareketlerinden kontrol edin.',
        'Belgede karekod (QR), ETTN veya doğrulama kodu varsa ilgili banka, GİB ya da e-Devlet ekranından teyit edin.',
        'Tutar, tarih veya alıcı satırlarında farklı yazı tipi, kalınlık ya da hiza kayması olup olmadığına yakınlaştırarak bakın.',
      ];
    } else if (widget.detectedMode == 'screenshot') {
      tips = [
        if (isHigh)
          'Bu ekran görüntüsünde düzenleme şüphesi var; tek başına kanıt olarak kullanmayın.',
        'Sohbet veya banka ekran görüntüleri kolayca taklit edilebilir; karşı tarafı bilinen numarasından ayrıca arayıp doğrulayın.',
        'Ödeme veya kimlik bilgisi isteniyorsa işlemin aslını ilgili uygulamanın kendi ekranından kontrol edin.',
      ];
    } else {
      tips = [
        if (isHigh)
          'Görselde oynama veya yapay zekâ izi görünüyor; paylaşmadan ya da güvenmeden önce kaynağını araştırın.',
        'Fotoğraf tamamen orijinal olsa bile başka bir ilandan/siteden çalınmış olabilir; şüpheli ilanlarda tersine görsel arama yapın.',
        'Satış ilanlarında ürünü görmeden veya güvenilir ödeme yöntemi kullanmadan kapora/ön ödeme göndermeyin.',
      ];
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF101B2E),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: guideColor.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.shield_outlined, color: guideColor, size: 20),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Dolandırıcılığa Karşı Ne Yapmalı?',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final tip in tips) _bulletLine(tip, guideColor),
        ],
      ),
    );
  }

  bool get _hasStructuredScores =>
      widget.elaScore != null && widget.aiScore != null;

  bool get _isElaFlag {
    final double score = widget.elaScore ?? 0.0;
    final double threshold = widget.detectedMode == 'document'
        ? 0.86
        : (widget.detectedMode == 'screenshot'
            ? 0.84
            : (widget.socialMediaDetected ? 0.78 : 0.72));
    if (widget.detectedMode == 'document' ||
        widget.detectedMode == 'screenshot') {
      return score >= threshold && widget.elaHotspotDetected;
    }
    return score >= threshold;
  }

  bool get _isAiFlag {
    final double score = widget.aiScore ?? 0.0;
    return widget.metadataAiDetected || score >= 0.65;
  }

  Color get _accentColor {
    if (widget.riskLevel == 'high' || widget.isManipulated) {
      return const Color(0xFFEF4444);
    }
    if (widget.riskLevel == 'medium') {
      return const Color(0xFFF59E0B);
    }
    return const Color(0xFF10B981);
  }

  IconData get _statusIcon {
    if (widget.riskLevel == 'high' || widget.isManipulated) {
      return Icons.warning_amber_rounded;
    }
    if (widget.riskLevel == 'medium') {
      return Icons.info_outline_rounded;
    }
    return Icons.verified_rounded;
  }

  String _riskBadgeLabel() {
    if (widget.riskLevel == 'high' || widget.isManipulated) {
      return 'Yüksek Risk';
    }
    if (widget.riskLevel == 'medium') {
      return 'Dikkat';
    }
    return 'Düşük Risk';
  }

  String _headline() {
    if (widget.isPdf) {
      if (widget.riskLevel == 'high' || widget.isManipulated) {
        return 'Belgede Müdahale İzi Bulundu';
      }
      if (widget.riskLevel == 'medium') {
        return 'Belgeyi Dikkatle İnceleyin';
      }
      return 'Belge Yapısı Tutarlı';
    }

    if (widget.metadataAiDetected) return 'Yapay Zekâ Üretimi Tespit Edildi';
    if (widget.riskLevel == 'high' || widget.isManipulated) {
      if (widget.copyMoveDetected && !_isElaFlag && !_isAiFlag) {
        return 'Kopyala-Yapıştır Şüphesi';
      }
      if (widget.detectedMode == 'document' &&
          widget.editingSoftwareDetected &&
          widget.editingSoftwareCategory == 'editor' &&
          !_isElaFlag &&
          !_isAiFlag) {
        return 'Belgede Düzenleme İzi';
      }
      if (_hasStructuredScores && _isAiFlag && _isElaFlag) {
        return 'Düzenleme ve Yapay Zekâ İzi';
      }
      if (_hasStructuredScores && _isAiFlag) return 'Yapay Zekâ İzi Bulundu';
      if (_hasStructuredScores && _isElaFlag) return 'Olası Montaj veya Düzenleme';
      return 'Düzenleme Şüphesi Bulundu';
    }
    if (widget.riskLevel == 'medium') {
      return 'İz Var, Dikkatle İnceleyin';
    }
    return 'Fotoğraf Doğal Görünüyor';
  }

  String _plainSummaryParagraph() {
    if (widget.isPdf) {
      if (widget.riskLevel == 'high' || widget.isManipulated) {
        return 'PDF dosyasının iç yapısı incelendiğinde bir düzenleme programı izi, imza sonrası değişiklik veya birden fazla şüpheli kayıt işareti görüldü. Bu belgeye dayanarak ödeme veya işlem yapmadan önce mutlaka resmî kaynaktan doğrulayın.';
      }
      if (widget.riskLevel == 'medium') {
        return 'Belgede doğrudan kesin sahtecilik denemese de dikkat edilmesi gereken bazı kayıt izleri (ek güncelleme katmanı, sonradan kaydetme veya resim formatlı belge gibi) bulundu. Önemli bir işlem öncesi kaynağı teyit etmeniz iyi olur.';
      }
      return 'PDF belgesinin kayıt yapısı, yazılım bilgisi ve tarih akışı incelendiğinde belirgin bir oynama izine rastlanmadı. Yine de finansal veya resmî belgeleri ilgili kurumun kendi uygulamasından doğrulamanız önerilir.';
    }

    if (widget.metadataAiDetected) {
      final reasonText = widget.metadataReason.isNotEmpty
          ? ' (${widget.metadataReason})'
          : '';
      return 'Bu görselin dosya bilgilerinde bir yapay zekâ aracı tarafından oluşturulduğunu gösteren dijital bir iz bulundu$reasonText. Bu nedenle görselin yapay zekâ üretimi olma ihtimali oldukça yüksektir.';
    }

    if (widget.isManipulated) {
      if (widget.copyMoveDetected && !_isElaFlag && !_isAiFlag) {
        return 'Fotoğrafın içinde birbirine çok benzeyen ve bir yerden diğerine kopyalanmış olabilecek bölgeler tespit edildi. Görsel İnceleme ekranında işaretli kutulara yakınlaştırarak kontrol edebilirsiniz.';
      }
      if (widget.detectedMode == 'document' &&
          widget.editingSoftwareDetected &&
          widget.editingSoftwareCategory == 'editor' &&
          !_isElaFlag &&
          !_isAiFlag) {
        return 'Bu belge görselinde ${widget.editingSoftwareName} düzenleme programı izi bulundu. Resmî bir dekont veya fatura için bu durum önemli bir risk işaretidir.';
      }
      if (_hasStructuredScores && _isAiFlag && _isElaFlag) {
        return 'Fotoğrafta hem yapay zekâ üretimine benzeyen pürüzsüz doku desenleri hem de sonradan müdahale edilmiş olabilecek bölgesel sıkıştırma farkları tespit edildi.';
      }
      if (_hasStructuredScores && _isAiFlag) {
        return 'Görseldeki yüzey dokuları, ışık geçişleri ve piksel düzeni gerçek bir kamera fotoğrafından farklılık gösteriyor. Yapay zekâ aracıyla üretilmiş olabilir.';
      }
      return 'Fotoğrafın bazı kısımları çevresindeki alanlardan farklı bir sıkıştırma ve doku izi taşıyor. Sonradan ekleme, silme veya kes-yapıştır yapılmış olabilir.';
    }

    if (widget.riskLevel == 'medium') {
      if (widget.editingSoftwareDetected) {
        return 'Belirgin bir montaj izi görünmese de dosya ${widget.editingSoftwareName} ile kaydedilmiş görünüyor. Sadece renk/kırpma yapılmış olabileceği gibi içerikte düzenleme de yapılmış olabilir.';
      }
      return 'Belirgin bir sahtecilik sonucu çıkmadı ancak küçük bir bölgede diğer alanlardan farklı bir iz görüldü. Görsel İnceleme bölümünden o alanı yakınlaştırıp kontrol edebilirsiniz.';
    }

    return 'Yapılan kontrollerde belirgin bir montaj, kopyala-yapıştır, düzenleme programı veya yapay zekâ üretimi izine rastlanmadı. Fotoğraf genel olarak doğal ve tutarlı görünüyor.';
  }

  List<Widget> _buildFindingCards() {
    if (widget.isPdf) {
      final info = widget.pdfInfo ?? const <String, dynamic>{};
      final designSw = widget.editingSoftwareDetected &&
          widget.editingSoftwareName.isNotEmpty;
      final bool hasProducerMismatch = info['has_producer_mismatch'] == true;
      final bool dateAnomaly = info['date_anomaly'] == true;
      final bool dateModifiedLater = info['date_modified_later'] == true;
      final int unexpRev = _toInt(info['unexplained_revisions']) ?? 0;
      final bool hasSig = info['has_digital_signature'] == true;
      final dynamic sigFull = info['signature_covers_whole_file'];
      final bool hasJs = info['has_javascript'] == true;
      final bool hasAnnot = info['has_annotations'] == true;
      final bool isImageOnly = info['is_image_only_pdf'] == true;

      final cards = <Widget>[
        _FindingCard(
          icon: Icons.edit_document,
          title: 'Yazılım ve Düzenleyici İzi',
          badge: designSw
              ? 'Riskli Araç'
              : (hasProducerMismatch ? 'Değişmiş' : 'Temiz'),
          badgeColor: designSw
              ? const Color(0xFFEF4444)
              : (hasProducerMismatch
                  ? const Color(0xFFF59E0B)
                  : const Color(0xFF10B981)),
          description: designSw
              ? 'Dosyada ${widget.editingSoftwareName} izi bulundu. Tasarım veya PDF değiştirme araçları dekont/fatura sahteciliğinde sık kullanılır.'
              : (hasProducerMismatch
                  ? 'Dosya ilk oluşturulduğundan farklı bir PDF yazılımıyla yeniden kaydedilmiş görünüyor.'
                  : 'Bilinen bir tasarım veya PDF düzenleme aracı izine rastlanmadı.'),
        ),
        const SizedBox(height: 10),
        _FindingCard(
          icon: Icons.history_rounded,
          title: 'Tarih ve Kayıt Katmanları',
          badge: dateAnomaly || unexpRev >= 2
              ? 'Tutarsız'
              : (dateModifiedLater || unexpRev == 1 ? 'Güncellenmiş' : 'Tutarlı'),
          badgeColor: dateAnomaly || unexpRev >= 2
              ? const Color(0xFFEF4444)
              : (dateModifiedLater || unexpRev == 1
                  ? const Color(0xFFF59E0B)
                  : const Color(0xFF10B981)),
          description: dateAnomaly
              ? 'Belgenin oluşturulma ve değiştirilme tarihleri birbiriyle çelişiyor.'
              : (unexpRev > 0
                  ? 'Belge ilk oluşturulduktan sonra $unexpRev ek güncelleme katmanı eklenmiş görünüyor.'
                  : (dateModifiedLater
                      ? 'Belge ilk oluşturulduktan sonra farklı bir zamanda tekrar kaydedilmiş.'
                      : 'Tek bir kayıt katmanı var ve tarih bilgilerinde çelişki görülmedi.')),
        ),
        const SizedBox(height: 10),
        _FindingCard(
          icon: Icons.verified_user_outlined,
          title: 'İmza ve Güvenlik Yapısı',
          badge: (hasSig && sigFull == false) || hasJs
              ? 'Riskli'
              : (hasSig ? 'İmza Var' : (hasAnnot ? 'Ek Katman' : 'Standart')),
          badgeColor: (hasSig && sigFull == false) || hasJs
              ? const Color(0xFFEF4444)
              : (hasSig
                  ? const Color(0xFF10B981)
                  : (hasAnnot
                      ? const Color(0xFFF59E0B)
                      : const Color(0xFF94A3B8))),
          description: (hasSig && sigFull == false)
              ? 'Belgedeki dijital imza sonrasında dosyaya ek veri yazılmış görünüyor.'
              : (hasJs
                  ? 'PDF içinde etkin betik (JavaScript) tespit edildi; güvenlik riski oluşturabilir.'
                  : (hasSig
                      ? 'Dosyanın tamamını kapsayan bir dijital imza alanı bulundu. Sertifika doğrulaması için resmî kurum veya Adobe Acrobat kullanın.'
                      : (hasAnnot
                          ? 'Belge üzerinde metin kutusu, şekil veya kapatma/damga gibi sonradan eklenmiş katmanlar var.'
                          : (isImageOnly
                              ? 'Belge seçilebilir metin içermiyor; sadece resimden oluşuyor.'
                              : 'Ek bir güvenlik riski veya imza bozulması görülmedi.')))),
        ),
      ];

      if (isImageOnly && widget.elaScore != null) {
        cards.add(const SizedBox(height: 10));
        cards.add(_buildMontageFinding());
      }
      return cards;
    }

    return [
      _buildMontageFinding(),
      const SizedBox(height: 10),
      _buildCopyMoveFinding(),
      const SizedBox(height: 10),
      _buildAiFinding(),
      const SizedBox(height: 10),
      _buildSoftwareFinding(),
      const SizedBox(height: 10),
      _buildSourceFinding(),
    ];
  }

  _FindingCard _buildMontageFinding() {
    final double ela = widget.elaScore ?? 0.0;
    if (!_hasStructuredScores) {
      return _FindingCard(
        icon: Icons.content_cut_rounded,
        title: 'Montaj ve Düzenleme Kontrolü',
        badge: widget.isManipulated ? 'Şüpheli' : 'Temiz',
        badgeColor: widget.isManipulated
            ? const Color(0xFFEF4444)
            : const Color(0xFF10B981),
        description: widget.isManipulated
            ? 'Fotoğrafın bazı bölümlerinde çevreyle uyumsuz doku farklılıkları görüldü.'
            : 'Kes-yapıştır veya sonradan ekleme izine rastlanmadı.',
      );
    }

    if (_isElaFlag) {
      return const _FindingCard(
        icon: Icons.content_cut_rounded,
        title: 'Montaj ve Düzenleme Kontrolü',
        badge: 'Şüpheli',
        badgeColor: Color(0xFFEF4444),
        description:
            'Görselin belirli kısımlarında çevreyle uyuşmayan sıkıştırma farkları bulundu. Sonradan ekleme veya silme yapılmış olabilir.',
      );
    }
    if (widget.elaHotspotDetected) {
      return const _FindingCard(
        icon: Icons.content_cut_rounded,
        title: 'Montaj ve Düzenleme Kontrolü',
        badge: 'Dikkat',
        badgeColor: Color(0xFFF59E0B),
        description:
            'Küçük bir alanda diğer bölgelere göre daha yoğun fark görüldü. Keskin kenarlı yazılardan, ışıklı kenarlardan ya da hafif bir düzenlemeden kaynaklanabilir.',
      );
    }
    if (ela >= 0.45) {
      return const _FindingCard(
        icon: Icons.content_cut_rounded,
        title: 'Montaj ve Düzenleme Kontrolü',
        badge: 'Hafif Fark',
        badgeColor: Color(0xFFF59E0B),
        description:
            'Genel yapı uyumlu olsa da bazı bölümlerde düşük seviyeli sıkıştırma farkları gözlemlendi.',
      );
    }
    return const _FindingCard(
      icon: Icons.content_cut_rounded,
      title: 'Montaj ve Düzenleme Kontrolü',
      badge: 'Temiz',
      badgeColor: Color(0xFF10B981),
      description:
          'Fotoğrafın tüm bölgeleri benzer bir sıkıştırma dengesine sahip. Sonradan eklenmiş bir parça izi görülmedi.',
    );
  }

  _FindingCard _buildCopyMoveFinding() {
    if (widget.copyMoveDetected) {
      return _FindingCard(
        icon: Icons.file_copy_outlined,
        title: 'Kopyala-Yapıştır (Klon) Kontrolü',
        badge: 'Şüpheli',
        badgeColor: const Color(0xFFEF4444),
        description:
            'Görselin iki farklı noktasında birbirine çok benzeyen doku eşleşmeleri bulundu (${widget.copyMoveMatches} nokta). Kusur kapatmak veya nesne çoğaltmak için kopyalama yapılmış olabilir.',
      );
    }
    return const _FindingCard(
      icon: Icons.file_copy_outlined,
      title: 'Kopyala-Yapıştır (Klon) Kontrolü',
      badge: 'Temiz',
      badgeColor: Color(0xFF10B981),
      description:
          'Görsel içinde aynı yerden kopyalanıp başka bir noktaya yapıştırılmış belirgin bir bölge bulunmadı.',
    );
  }

  _FindingCard _buildAiFinding() {
    final double ai = widget.aiScore ?? 0.0;
    if (widget.metadataAiDetected) {
      final reasonText = widget.metadataReason.isNotEmpty
          ? ' (${widget.metadataReason})'
          : '';
      return _FindingCard(
        icon: Icons.auto_awesome_rounded,
        title: 'Yapay Zekâ Kontrolü',
        badge: 'İmza Var',
        badgeColor: const Color(0xFFEF4444),
        description:
            'Dosya bilgilerinde doğrudan yapay zekâ üretimi olduğunu belirten bir etiket bulundu$reasonText.',
      );
    }
    if (_isAiFlag) {
      return const _FindingCard(
        icon: Icons.auto_awesome_rounded,
        title: 'Yapay Zekâ Kontrolü',
        badge: 'Şüpheli',
        badgeColor: Color(0xFFEF4444),
        description:
            'Görselin pürüzsüzlüğü ve piksel dağılımı, gerçek bir kameradan çok yapay zekâ üretimi görsellere benziyor.',
      );
    }
    if (ai >= 0.40) {
      return const _FindingCard(
        icon: Icons.auto_awesome_rounded,
        title: 'Yapay Zekâ Kontrolü',
        badge: 'Kısmi İz',
        badgeColor: Color(0xFFF59E0B),
        description:
            'Doğal özellikler ağırlıkta olsa da bazı yüzeylerde aşırı yumuşaklık veya filtre benzeri izler fark edildi.',
      );
    }
    return const _FindingCard(
      icon: Icons.auto_awesome_rounded,
      title: 'Yapay Zekâ Kontrolü',
      badge: 'Doğal',
      badgeColor: Color(0xFF10B981),
      description:
          'Fotoğrafın dokusu ve detay yapısı doğal kamera görüntüsüne uygun; belirgin bir yapay zekâ izi bulunmadı.',
    );
  }

  _FindingCard _buildSoftwareFinding() {
    if (!widget.editingSoftwareDetected) {
      return const _FindingCard(
        icon: Icons.brush_outlined,
        title: 'Düzenleme Programı İzi',
        badge: 'Temiz',
        badgeColor: Color(0xFF10B981),
        description:
            'Dosya bilgilerinde Photoshop, Canva veya PicsArt gibi bilinen bir düzenleme uygulaması izine rastlanmadı.',
      );
    }

    final String name = widget.editingSoftwareName;
    if (widget.editingSoftwareCategory == 'editor') {
      return _FindingCard(
        icon: Icons.brush_outlined,
        title: 'Düzenleme Programı İzi',
        badge: 'Düzenleyici',
        badgeColor: widget.detectedMode == 'document'
            ? const Color(0xFFEF4444)
            : const Color(0xFFF59E0B),
        description:
            'Bu görsel $name ile kaydedilmiş görünüyor. Resmî evrak veya dekont ise mutlaka orijinal kaynaktan teyit edin.',
      );
    }
    if (widget.editingSoftwareCategory == 'retouch') {
      return _FindingCard(
        icon: Icons.brush_outlined,
        title: 'Düzenleme Programı İzi',
        badge: 'Rötuş',
        badgeColor: const Color(0xFFF59E0B),
        description:
            'Dosyada $name rötuş/düzenleme uygulaması izi tespit edildi.',
      );
    }
    return _FindingCard(
      icon: Icons.brush_outlined,
      title: 'Düzenleme Programı İzi',
      badge: 'Renk Ayarı',
      badgeColor: const Color(0xFF33D4FF),
      description:
          'Dosya $name ile işlenmiş görünüyor. Bu tür araçlar genelde ışık ve renk ayarı için kullanılır; ancak içerik değişikliği ihtimalini de göz ardı etmeyin.',
    );
  }

  _FindingCard _buildSourceFinding() {
    if (widget.cameraExifDetected && !widget.metadataAiDetected) {
      return const _FindingCard(
        icon: Icons.camera_enhance_outlined,
        title: 'Kamera ve Dosya Bilgisi',
        badge: 'Doğrulandı',
        badgeColor: Color(0xFF10B981),
        description:
            'Dosyada gerçek bir telefon veya fotoğraf makinesiyle çekildiğini destekleyen çekim bilgileri bulundu.',
      );
    }
    if (widget.detectedMode == 'screenshot') {
      return const _FindingCard(
        icon: Icons.screenshot_outlined,
        title: 'Kamera ve Dosya Bilgisi',
        badge: 'Ekran Gör.',
        badgeColor: Color(0xFF33D4FF),
        description:
            'Ekran görüntüleri orijinal kamera verisi taşımaz. Yazı kenarları keskin olduğu için değerlendirme toleranslı yapıldı.',
      );
    }
    if (widget.socialMediaDetected) {
      return const _FindingCard(
        icon: Icons.info_outline_rounded,
        title: 'Kamera ve Dosya Bilgisi',
        badge: 'Paylaşılmış',
        badgeColor: Color(0xFF33D4FF),
        description:
            'Bu görsel WhatsApp veya sosyal medya gibi bir uygulamadan indirilmiş olabilir. Bu uygulamalar görüntüyü yeniden sıkıştırdığı için sonuç daha dengeli hesaplandı.',
      );
    }
    return const _FindingCard(
      icon: Icons.camera_enhance_outlined,
      title: 'Kamera ve Dosya Bilgisi',
      badge: 'Bilgi Yok',
      badgeColor: Color(0xFF94A3B8),
      description:
          'Dosyada kamera bilgisi yer almıyor. İnternetten indirilen, düzenlenip kaydedilen veya ekran görüntüsü alınan dosyalarda bu durum normaldir.',
    );
  }

  Widget _buildPdfDetailsCard() {
    final info = widget.pdfInfo ?? const <String, dynamic>{};
    final int pages = _toInt(info['page_count']) ?? 1;
    final String version = info['pdf_version']?.toString() ?? '-';
    final int sizeBytes = _toInt(info['file_size_bytes']) ?? 0;
    final String creator = info['creator']?.toString() ?? '';
    final String producer = info['producer']?.toString() ?? '';
    final String createDate = info['creation_date_display']?.toString() ?? '';
    final String modDate = info['mod_date_display']?.toString() ?? '';
    final int revisions = _toInt(info['logical_revisions']) ?? 1;
    final bool hasSig = info['has_digital_signature'] == true;
    final dynamic sigFull = info['signature_covers_whole_file'];
    final bool isImageOnly = info['is_image_only_pdf'] == true;
    final bool isEncrypted = info['is_encrypted'] == true;
    final positiveSignals = _toStringList(info['positive_signals']);
    final infoNotes = _toStringList(info['info_notes']);

    String sigLabel = 'Yok';
    if (hasSig) {
      if (sigFull == true) {
        sigLabel = 'Var (Tüm dosyayı kapsıyor)';
      } else if (sigFull == false) {
        sigLabel = 'Var (İmza sonrası ek veri!)';
      } else {
        sigLabel = 'Var (Yapı kontrol edilemedi)';
      }
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF101B2E),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFF233552)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.picture_as_pdf_rounded,
                  color: Color(0xFF33D4FF), size: 20),
              SizedBox(width: 8),
              Text(
                'PDF Belge Özeti',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _infoRow('Dosya', widget.fileName),
          _infoRow('Sayfa / Sürüm', '$pages sayfa • PDF $version'),
          if (sizeBytes > 0) _infoRow('Boyut', _formatBytes(sizeBytes)),
          _infoRow('İçerik Türü',
              isImageOnly ? 'Sadece resim (tarama)' : 'Metin içeren PDF'),
          _infoRow(
              'Oluşturan Yazılım', creator.isNotEmpty ? creator : 'Belirtilmemiş'),
          _infoRow('Üreten (Kaydeden)',
              producer.isNotEmpty ? producer : 'Belirtilmemiş'),
          if (createDate.isNotEmpty) _infoRow('İlk Oluşturma', createDate),
          if (modDate.isNotEmpty) _infoRow('Son Değiştirme', modDate),
          _infoRow('Kayıt Katmanı',
              revisions == 1 ? '1 (Tek kayıt)' : '$revisions katman'),
          _infoRow('Dijital İmza', sigLabel),
          if (isEncrypted) _infoRow('Şifreleme', 'Şifreli / kısıtlı PDF'),
          if (positiveSignals.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final s in positiveSignals)
              _bulletLine(s, const Color(0xFF34D399)),
          ],
          if (infoNotes.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (final n in infoNotes) _bulletLine(n, const Color(0xFF7DD3FC)),
          ],
        ],
      ),
    );
  }

  Widget _buildVisualInspectionSection() {
    final bool hasImage = widget.originalImageBytes != null;
    final bool hasHeatmap = widget.heatmapBytes != null;
    if (!hasImage && !hasHeatmap) return const SizedBox.shrink();

    final chips = <Widget>[];
    if (hasImage && widget.suspiciousRegions.isNotEmpty) {
      chips.add(_viewerModeChip(_ViewerMode.regions, 'Bölgeler'));
    }
    if (hasImage && hasHeatmap) {
      chips.add(_viewerModeChip(_ViewerMode.compare, 'Karşılaştır'));
    }
    if (hasHeatmap) {
      chips.add(_viewerModeChip(_ViewerMode.heatmap, 'Isı Haritası'));
    }
    if (hasImage) {
      chips.add(_viewerModeChip(_ViewerMode.original, 'Orijinal'));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              'Görsel İnceleme',
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            if (_isZoomed && _viewerMode != _ViewerMode.compare)
              TextButton.icon(
                onPressed: _resetZoom,
                icon: const Icon(Icons.zoom_out_map_rounded,
                    size: 16, color: Color(0xFF33D4FF)),
                label: const Text(
                  'Sıfırla',
                  style: TextStyle(
                    color: Color(0xFF33D4FF),
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),
        if (chips.length > 1) ...[
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (int i = 0; i < chips.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  chips[i],
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),

        Container(
          height: 315,
          decoration: BoxDecoration(
            color: const Color(0xFF0E182B),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: const Color(0xFF233552)),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: _buildViewerContent(),
          ),
        ),

        if (_viewerMode == _ViewerMode.compare && hasImage && hasHeatmap) ...[
          const SizedBox(height: 4),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: const Color(0xFF33D4FF),
              inactiveTrackColor: const Color(0xFF233552),
              thumbColor: const Color(0xFF33D4FF),
              overlayColor: const Color(0xFF33D4FF).withValues(alpha: 0.2),
              trackHeight: 3,
            ),
            child: Slider(
              value: _comparePosition,
              onChanged: (v) => setState(() => _comparePosition = v),
            ),
          ),
        ],

        const SizedBox(height: 6),
        Text(
          _viewerHintText(),
          style: const TextStyle(
            fontSize: 12,
            height: 1.45,
            color: Color(0xFF94A3B8),
          ),
        ),
      ],
    );
  }

  String _viewerHintText() {
    switch (_viewerMode) {
      case _ViewerMode.regions:
        return 'İşaretli kutular diğer alanlardan farklı sıkıştırılan veya birbirine benzeyen (klon) bölgeleri gösterir. İki parmağınızla yakınlaştırabilirsiniz.';
      case _ViewerMode.compare:
        return 'Çizgiyi sağa veya sola kaydırarak orijinal fotoğraf ile renkli fark haritasını karşılaştırın. Mavi/yeşil alanlar uyumlu, sarı/kırmızı alanlar daha belirgin farkları gösterir.';
      case _ViewerMode.heatmap:
        return 'Mavi ve yeşil alanlar genellikle uyumlu bölgeleri; sarı ve kırmızı alanlar diğer yerlerden farklı sıkıştırılan veya yoğun detaylı bölgeleri gösterir. İki parmağınızla yakınlaştırabilirsiniz.';
      case _ViewerMode.original:
        return 'Detayları incelemek için iki parmağınızla fotoğrafı yakınlaştırabilirsiniz.';
    }
  }

  Widget _viewerModeChip(_ViewerMode mode, String label) {
    final bool active = _viewerMode == mode;
    return ChoiceChip(
      label: Text(label),
      selected: active,
      onSelected: (_) => _switchViewerMode(mode),
      selectedColor: const Color(0xFF1EC4F8).withValues(alpha: 0.22),
      backgroundColor: const Color(0xFF101B2E),
      side: BorderSide(
        color: active ? const Color(0xFF33D4FF) : const Color(0xFF283B57),
      ),
      labelStyle: TextStyle(
        color: active ? Colors.white : const Color(0xFF94A3B8),
        fontSize: 12.5,
        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
      ),
      showCheckmark: false,
    );
  }

  Widget _buildViewerContent() {
    final hasImage = widget.originalImageBytes != null;
    final hasHeatmap = widget.heatmapBytes != null;

    if (_viewerMode == _ViewerMode.compare && hasImage && hasHeatmap) {
      return Center(
        child: _imageAspectRatio != null
            ? AspectRatio(
                aspectRatio: _imageAspectRatio!,
                child: _buildBeforeAfterSlider(),
              )
            : _buildBeforeAfterSlider(),
      );
    }

    return InteractiveViewer(
      transformationController: _zoomController,
      minScale: 1.0,
      maxScale: 4.5,
      onInteractionEnd: (_) {
        final bool nowZoomed =
            _zoomController.value.getMaxScaleOnAxis() > 1.05;
        if (nowZoomed != _isZoomed && mounted) {
          setState(() => _isZoomed = nowZoomed);
        }
      },
      child: Center(
        child: _buildStaticViewerLayer(),
      ),
    );
  }

  Widget _buildStaticViewerLayer() {
    if (_viewerMode == _ViewerMode.heatmap && widget.heatmapBytes != null) {
      return Image.memory(widget.heatmapBytes!, fit: BoxFit.contain);
    }
    if (widget.originalImageBytes == null) {
      if (widget.heatmapBytes != null) {
        return Image.memory(widget.heatmapBytes!, fit: BoxFit.contain);
      }
      return const SizedBox.shrink();
    }

    if (_viewerMode == _ViewerMode.regions &&
        widget.suspiciousRegions.isNotEmpty &&
        _imageAspectRatio != null) {
      return AspectRatio(
        aspectRatio: _imageAspectRatio!,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Image.memory(widget.originalImageBytes!, fit: BoxFit.fill),
            CustomPaint(
              painter: _RegionsOverlayPainter(widget.suspiciousRegions),
            ),
          ],
        ),
      );
    }

    return Image.memory(widget.originalImageBytes!, fit: BoxFit.contain);
  }

  Widget _buildBeforeAfterSlider() {
    final fit = _imageAspectRatio != null ? BoxFit.fill : BoxFit.contain;
    return LayoutBuilder(
      builder: (context, constraints) {
        final double w = constraints.maxWidth;
        final double dividerX = (w * _comparePosition).clamp(0.0, w);

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) {
            if (w > 0) {
              setState(
                () =>
                    _comparePosition = (d.localPosition.dx / w).clamp(0.0, 1.0),
              );
            }
          },
          onHorizontalDragUpdate: (d) {
            if (w > 0) {
              setState(
                () =>
                    _comparePosition = (d.localPosition.dx / w).clamp(0.0, 1.0),
              );
            }
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Sağ taraf: Isı Haritası
              Image.memory(widget.heatmapBytes!, fit: fit),
              // Sol taraf: Orijinal Görsel
              ClipRect(
                clipper: _LeftClipper(_comparePosition),
                child: Image.memory(widget.originalImageBytes!, fit: fit),
              ),
              // Dikey ayraç çizgisi ve tutamak
              Positioned(
                left: dividerX - 1.2,
                top: 0,
                bottom: 0,
                child: Container(
                  width: 2.4,
                  color: const Color(0xFF33D4FF),
                ),
              ),
              Positioned(
                left: (dividerX - 16).clamp(0.0, math.max(0.0, w - 32)),
                top: (constraints.maxHeight / 2) - 16,
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFF0A1426).withValues(alpha: 0.9),
                    border: Border.all(
                      color: const Color(0xFF33D4FF),
                      width: 2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFF33D4FF).withValues(alpha: 0.45),
                        blurRadius: 10,
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.compare_arrows_rounded,
                    size: 18,
                    color: Colors.white,
                  ),
                ),
              ),
              // Köşe etiketleri
              Positioned(
                left: 8,
                top: 8,
                child: _overlayTag('Orijinal'),
              ),
              Positioned(
                right: 8,
                top: 8,
                child: _overlayTag('Isı Haritası'),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _overlayTag(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withValues(alpha: 0.2)),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: Colors.white,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final accentColor = _accentColor;
    final percentText = '%${(widget.confidence * 100).toStringAsFixed(0)}';
    final shortHash = widget.sha256.length >= 16
        ? '${widget.sha256.substring(0, 8)}...${widget.sha256.substring(widget.sha256.length - 8)}'
        : widget.sha256;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Ön İnceleme Raporu',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
        ),
        backgroundColor: const Color(0xFF060C18),
        centerTitle: true,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => Navigator.of(context).pop(),
        ),
      ),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFF060C18),
              Color(0xFF0A1426),
              Color(0xFF0B172B),
            ],
          ),
        ),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Ana Sonuç Kartı
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: const Color(0xFF101B2E),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: accentColor.withValues(alpha: 0.55),
                      width: 1.5,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: accentColor.withValues(alpha: 0.15),
                        ),
                        child: Icon(_statusIcon, color: accentColor, size: 32),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 9, vertical: 3),
                              decoration: BoxDecoration(
                                color: accentColor.withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                    color: accentColor.withValues(alpha: 0.5)),
                              ),
                              child: Text(
                                _riskBadgeLabel(),
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: accentColor,
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _headline(),
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w800,
                                color: accentColor,
                              ),
                            ),
                            const SizedBox(height: 5),
                            Text(
                              'Değerlendirme Güveni: $percentText',
                              style: const TextStyle(
                                fontSize: 13.5,
                                color: Color(0xFFCBD5E1),
                              ),
                            ),
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: LinearProgressIndicator(
                                value: widget.confidence,
                                minHeight: 7,
                                backgroundColor: const Color(0xFF233552),
                                valueColor:
                                    AlwaysStoppedAnimation<Color>(accentColor),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // Kısa ve Anlaşılır Özet Kartı
                Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: const Color(0xFF101B2E),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: const Color(0xFF233552)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.fact_check_outlined,
                              color: Color(0xFF33D4FF), size: 20),
                          SizedBox(width: 8),
                          Text(
                            'Bu Sonuç Ne Anlama Geliyor?',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        _plainSummaryParagraph(),
                        style: const TextStyle(
                          fontSize: 13.8,
                          height: 1.55,
                          color: Color(0xFFD5DFEC),
                        ),
                      ),
                      if (widget.riskReasons.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        const Text(
                          'Öne Çıkan Bulgular:',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFFDE68A),
                          ),
                        ),
                        const SizedBox(height: 6),
                        for (final reason in widget.riskReasons)
                          _bulletLine(reason, accentColor),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // PDF Detay Kartı
                if (widget.isPdf) ...[
                  _buildPdfDetailsCard(),
                  const SizedBox(height: 16),
                ],

                // Görsel İnceleme (Bölgeler / Slider / Isı Haritası / Orijinal)
                if (widget.originalImageBytes != null ||
                    widget.heatmapBytes != null) ...[
                  _buildVisualInspectionSection(),
                  const SizedBox(height: 18),
                ],

                // Kontrol Kartları
                const Text(
                  'Yapılan Kontroller',
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 10),
                ..._buildFindingCards(),
                const SizedBox(height: 16),

                // Dolandırıcılığa Karşı Güvenlik Rehberi
                _buildSafetyGuideCard(),
                const SizedBox(height: 16),

                // SHA-256 Dosya Parmak İzi
                if (widget.sha256.isNotEmpty) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 11),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0E182B),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFF1F304A)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.fingerprint_rounded,
                            color: Color(0xFF33D4FF), size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Dosya Parmak İzi (SHA-256)',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: Color(0xFF94A3B8),
                                ),
                              ),
                              Text(
                                shortHash,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFE2E8F0),
                                ),
                              ),
                            ],
                          ),
                        ),
                        TextButton(
                          onPressed: _copySha256,
                          child: const Text(
                            'Kopyala',
                            style: TextStyle(
                              color: Color(0xFF33D4FF),
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                ],

                // İsteğe Bağlı Teknik Detaylar
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF0E182B),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFF1F304A)),
                  ),
                  child: Theme(
                    data: Theme.of(context)
                        .copyWith(dividerColor: Colors.transparent),
                    child: ExpansionTile(
                      iconColor: const Color(0xFF94A3B8),
                      collapsedIconColor: const Color(0xFF64748B),
                      leading: const Icon(Icons.analytics_outlined,
                          color: Color(0xFF33D4FF), size: 20),
                      title: const Text(
                        'Teknik Detaylar (İsteğe Bağlı)',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFFCBD5E1),
                        ),
                      ),
                      childrenPadding:
                          const EdgeInsets.fromLTRB(16, 0, 16, 14),
                      children: [
                        _techRow('Analiz Modu', widget.detectedMode),
                        if (widget.elaScore != null)
                          _techRow('ELA Montaj Skoru',
                              '%${(widget.elaScore! * 100).toStringAsFixed(1)}'),
                        if (widget.aiScore != null)
                          _techRow('Birleşik AI Skoru',
                              '%${(widget.aiScore! * 100).toStringAsFixed(1)}'),
                        if (widget.dlAiScore != null)
                          _techRow('EfficientNet-B0 AI Skoru',
                              '%${(widget.dlAiScore! * 100).toStringAsFixed(1)}'),
                        if (widget.fftScore != null)
                          _techRow('Piksel / Frekans (FFT) Skoru',
                              '%${(widget.fftScore! * 100).toStringAsFixed(1)}'),
                        if (!widget.isPdf)
                          _techRow('Klon Eşleşmesi',
                              '${widget.copyMoveMatches} nokta'),
                        if (widget.exifSoftware.isNotEmpty)
                          _techRow('Kayıtlı Yazılım', widget.exifSoftware),
                        if (widget.sha256.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          SelectableText(
                            'SHA-256: ${widget.sha256}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFF94A3B8),
                            ),
                          ),
                        ],
                        const SizedBox(height: 8),
                        Text(
                          widget.rawSummary,
                          style: const TextStyle(
                            fontSize: 12,
                            height: 1.45,
                            color: Color(0xFF94A3B8),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 14),

                const Text(
                  'Not: Hiçbir yapay zekâ sistemi %100 kesin değildir. Bu rapor yalnızca fikir vermek amacıyla hazırlanmış bir ön incelemedir.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.4,
                    color: Color(0xFF64748B),
                  ),
                ),
                const SizedBox(height: 16),

                OutlinedButton.icon(
                  onPressed: _copyReportSummary,
                  icon: const Icon(
                    Icons.copy_all_rounded,
                    color: Color(0xFF33D4FF),
                    size: 20,
                  ),
                  label: const Text(
                    'Özet Raporu Kopyala',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    side: const BorderSide(color: Color(0xFF2B3E59), width: 1.3),
                    backgroundColor: const Color(0xFF101B2E),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                ),
                const SizedBox(height: 10),

                ElevatedButton.icon(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.arrow_back_rounded,
                      color: Color(0xFF041322)),
                  label: const Text(
                    'Yeni Dosya Analiz Et',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF041322),
                    ),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF28C8F5),
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 128,
            child: Text(
              label,
              style: const TextStyle(fontSize: 12.5, color: Color(0xFF94A3B8)),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: Color(0xFFE2E8F0),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _bulletLine(String text, Color dotColor) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(top: 6, right: 8),
            width: 6,
            height: 6,
            decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
          ),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 13,
                height: 1.4,
                color: Color(0xFFE2E8F0),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _techRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 12.5, color: Color(0xFF94A3B8)),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: Color(0xFFE2E8F0),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LeftClipper extends CustomClipper<Rect> {
  final double fraction;

  const _LeftClipper(this.fraction);

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width * fraction.clamp(0.0, 1.0), size.height);

  @override
  bool shouldReclip(covariant _LeftClipper oldClipper) =>
      oldClipper.fraction != fraction;
}

class _RegionsOverlayPainter extends CustomPainter {
  final List<_SuspiciousRegion> regions;

  const _RegionsOverlayPainter(this.regions);

  @override
  void paint(Canvas canvas, Size size) {
    for (int i = 0; i < regions.length; i++) {
      final r = regions[i];
      final bool isCopyMove = r.type == 'copy_move';
      final Color color =
          isCopyMove ? const Color(0xFFD946EF) : const Color(0xFFF97316);

      final Rect rect = Rect.fromLTWH(
        r.x * size.width,
        r.y * size.height,
        r.w * size.width,
        r.h * size.height,
      );

      final fillPaint = Paint()
        ..color = color.withValues(alpha: 0.14)
        ..style = PaintingStyle.fill;
      final strokePaint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2;

      final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(5));
      canvas.drawRRect(rrect, fillPaint);
      canvas.drawRRect(rrect, strokePaint);

      final shortLabel = isCopyMove ? 'Klon ${i + 1}' : 'Fark ${i + 1}';
      final tp = TextPainter(
        text: TextSpan(
          text: shortLabel,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: math.max(30.0, size.width - 8));

      final double tagW = tp.width + 10;
      final double tagH = tp.height + 4;
      final double tagX = rect.left.clamp(0.0, math.max(0.0, size.width - tagW));
      final double preferredTop = rect.top - tagH - 2;
      final double tagY = preferredTop >= 2
          ? preferredTop
          : (rect.top + 2).clamp(0.0, math.max(0.0, size.height - tagH));

      final tagRRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(tagX, tagY, tagW, tagH),
        const Radius.circular(6),
      );
      canvas.drawRRect(tagRRect, Paint()..color = color.withValues(alpha: 0.9));
      tp.paint(canvas, Offset(tagX + 5, tagY + 2));
    }
  }

  @override
  bool shouldRepaint(covariant _RegionsOverlayPainter oldDelegate) =>
      oldDelegate.regions != regions;
}

class _FindingCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String badge;
  final Color badgeColor;
  final String description;

  const _FindingCard({
    required this.icon,
    required this.title,
    required this.badge,
    required this.badgeColor,
    required this.description,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF101B2E),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF233552)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: const Color(0xFF33D4FF), size: 19),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: badgeColor.withValues(alpha: 0.5)),
                ),
                child: Text(
                  badge,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: badgeColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            description,
            style: const TextStyle(
              fontSize: 13,
              height: 1.45,
              color: Color(0xFFCBD5E1),
            ),
          ),
        ],
      ),
    );
  }
}