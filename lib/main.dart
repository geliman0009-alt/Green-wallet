// Green Wallet — catatan pengeluaran & pemasukan + scan struk.
// Satu file: tempel ke lib/main.dart proyek Flutter.
// Paket: sqflite, path_provider, intl, image_picker,
//        google_mlkit_text_recognition
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

void main() => runApp(const GreenWalletApp());

const _hijau = Color(0xFF16A34A);
const _hijauGelap = Color(0xFF14532D);
const _merah = Color(0xFFDC2626);

final _rupiah = NumberFormat.currency(
  locale: 'id_ID',
  symbol: 'Rp ',
  decimalDigits: 0,
);
String rp(int v) => _rupiah.format(v);

const _namaBulan = [
  'Januari', 'Februari', 'Maret', 'April', 'Mei', 'Juni',
  'Juli', 'Agustus', 'September', 'Oktober', 'November', 'Desember',
];
String labelBulan(DateTime d) => '${_namaBulan[d.month - 1]} ${d.year}';
String labelTanggal(DateTime d) =>
    '${d.day} ${_namaBulan[d.month - 1]} ${d.year}';

const kategoriPengeluaran = [
  'Makan & Minum', 'Belanja', 'beli bensin', 'bayar parkir',
  'Transportasi', 'Tagihan', 'Kesehatan', 'Hiburan', 'Lainnya',
];
const sumberPemasukan = [
  'Gaji', 'Bonus', 'Jualan', 'Transfer', 'Lainnya',
];

// ---------------------------------------------------------------- model
class Transaksi {
  Transaksi({
    this.id,
    required this.jenis, // 'pengeluaran' | 'pemasukan'
    required this.jumlah,
    required this.kategori,
    required this.catatan,
    required this.tanggal,
  });

  int? id;
  String jenis;
  int jumlah;
  String kategori;
  String catatan;
  DateTime tanggal;

  bool get masuk => jenis == 'pemasukan';

  Map<String, Object?> toMap() => {
        'id': id,
        'jenis': jenis,
        'jumlah': jumlah,
        'kategori': kategori,
        'catatan': catatan,
        'tanggal': tanggal.toIso8601String().substring(0, 10),
      };

  factory Transaksi.fromMap(Map<String, Object?> m) => Transaksi(
        id: m['id'] as int?,
        jenis: m['jenis'] as String,
        jumlah: m['jumlah'] as int,
        kategori: m['kategori'] as String,
        catatan: (m['catatan'] as String?) ?? '',
        tanggal: DateTime.parse(m['tanggal'] as String),
      );
}

// ---------------------------------------------------------------- database
class Db {
  static Database? _db;

  static Future<Database> get db async {
    if (_db != null) return _db!;
    final dir = await getApplicationDocumentsDirectory();
    _db = await openDatabase(
      '${dir.path}/green_wallet.db',
      version: 1,
      onCreate: (db, v) => db.execute('''
        CREATE TABLE transaksi(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          jenis TEXT NOT NULL,
          jumlah INTEGER NOT NULL,
          kategori TEXT NOT NULL,
          catatan TEXT NOT NULL DEFAULT '',
          tanggal TEXT NOT NULL
        )'''),
    );
    return _db!;
  }

  static Future<List<Transaksi>> sebulan(DateTime bulan) async {
    final d = await db;
    final awal = DateTime(bulan.year, bulan.month, 1);
    final akhir = DateTime(bulan.year, bulan.month + 1, 1);
    final rows = await d.query(
      'transaksi',
      where: 'tanggal >= ? AND tanggal < ?',
      whereArgs: [
        awal.toIso8601String().substring(0, 10),
        akhir.toIso8601String().substring(0, 10),
      ],
      orderBy: 'tanggal DESC, id DESC',
    );
    return rows.map(Transaksi.fromMap).toList();
  }

  static Future<void> simpan(Transaksi t) async {
    final d = await db;
    if (t.id == null) {
      t.id = await d.insert('transaksi', t.toMap());
    } else {
      await d.update('transaksi', t.toMap(),
          where: 'id = ?', whereArgs: [t.id]);
    }
  }

  static Future<void> hapus(int id) async {
    final d = await db;
    await d.delete('transaksi', where: 'id = ?', whereArgs: [id]);
  }
}

// ---------------------------------------------------------------- parser struk
/// Ambil TOTAL paling bawah struk (sesudah subtotal/diskon), bukan
/// subtotal, harga item, nomor rekening, atau tulisan pinggir kertas.
/// Hasil hanya usulan — pengguna konfirmasi di formulir sebelum simpan.
class HasilScan {
  int total = 0;
  DateTime? tanggal;
  String toko = '';
  String? kategori;
}

class StrukParser {
  static final _angka = RegExp(
    r'(rp\.?|idr)?\s*(\d{1,3}(?:\s*[.,]\s*\d{3})+(?:[.,]\d{2})?'
    r'|\d{1,3}[.,]\d{1,2}(?!\d)'
    r'|\d{1,3}(?:\s\d{3})+(?!\d)|\d+)(?:\s*,-)?',
    caseSensitive: false,
  );

  static final _samarkan = <RegExp>[
    RegExp(r'\b\d{2}\.\d{3}\.\d{3}\.\d-\d{3}\.\d{3}\b'), // NPWP
    RegExp(r'(?:\+?62|0)8\d[\d\s\-]{7,}\d'), // telepon/HP
    RegExp(r'\b20\d{2}[/\-.]\d{1,2}[/\-.]\d{1,2}\b'), // tanggal ISO
    RegExp(r'\b\d{1,2}[/\-.]\d{1,2}[/\-.]\d{2,4}\b'), // tanggal
    RegExp(r'\b\d{1,2}[:.]\d{2}(?:[:.]\d{2})?\b'), // jam
    RegExp(r'\b\d(?:[ \-]\d){9,}\b'), // kartu/rekening berkelompok
    RegExp(r'\b\d{10,}\b'), // rekening/ID polos
    RegExp(r'\b\d{4,}exp\d+\b', caseSensitive: false), // pinggir BCA
    RegExp(r'\bexp\d+\b', caseSensitive: false),
    RegExp(r'\bccc[.\d/]*\b', caseSensitive: false),
    RegExp(r'\bsinv[-\d]*\b', caseSensitive: false),
    RegExp(r'\b0{3,}\d+\b'), // order ID 00041969
  ];

  static const _abaikan = [
    'rekening', 'no rek', 'norek', 'account', 'kartu', 'card',
    'telepon', 'telp', 'phone', 'whatsapp', 'npwp', 'member',
    'poin', 'point', 'saldo', 'balance', 'limit', 'kembali',
    'kembalian', 'change', 'tunai', 'cash', 'diskon', 'discount',
    'hemat', 'potongan', 'voucher', 'promo', 'pajak', 'ppn',
    'biaya admin', 'admin fee', 'antrian', 'meja', 'kasir',
    'terminal', 'trace', 'referensi', 'no transaksi', 'no struk',
    'invoice', 'inv id', 'sinv', 'order id', 'barcode', 'tanggal',
    'date', 'time', 'sales', 'waktu', 'tgl', 'alamat', 'jalan',
    'customer', 'pelanggan', 'persen',
  ];

  static const _labelKuat = [
    'grandtotal', 'totalbayar', 'totalpembayaran', 'totalbelanja',
    'totaltagihan', 'totaltransaksi', 'totalharga', 'hargatotal',
    'jumlahbayar', 'jumlahpembayaran', 'totaltransfer',
    'jumlahtagihan', 'amountdue', 'balancedue', 'totaldue',
    'harusdibayar', 'yangharusdibayar', 'totalyangdibayar',
  ];

  static const _totalBukanBayar = [
    'totalpoin', 'totalpoint', 'totaldiskon', 'totalhemat',
    'totalitem', 'totalqty', 'totalpcs', 'totalkembali',
    'totaltunai', 'totalpotongan', 'totalvoucher', 'totalbarang',
  ];

  static String _normal(String s) => s
      .toLowerCase()
      .replaceAll('t0tal', 'total')
      .replaceAll('tota1', 'total')
      .replaceAll('totai', 'total')
      .replaceAll('jum1ah', 'jumlah')
      .replaceAll('nomina1', 'nominal');

  static String _rapat(String s) => s.replaceAll(RegExp(r'[^a-z]'), '');

  static bool _noisePinggir(String low) {
    if (low.contains('total') || low.contains('idr')) return false;
    final r = _rapat(low);
    if (r == 'bca' || r.isEmpty) return true;
    if (RegExp(r'\d{4,}exp\d+').hasMatch(low)) return true;
    if (RegExp(r'\bexp\d+\b').hasMatch(low) && r.length <= 12) return true;
    if (RegExp(r'\bccc[.\d/]*\b').hasMatch(low) && r.length <= 12) {
      return true;
    }
    return false;
  }

  static bool _diabaikan(String low) =>
      _abaikan.any((k) => low.contains(k));

  static int _skorLabel(String low) {
    final r = _rapat(low);
    if (_labelKuat.any((k) => r.contains(k))) return 100;
    if (r.contains('nominaltransfer') || r.contains('jumlahtransfer')) {
      return 90;
    }
    // Baris gabungan "Sub Total ... Discount ... Total ...": buang
    // subtotal & total-bukan-bayar; sisa "total" = total final.
    var sisa = r.replaceAll('subtotal', '');
    for (final k in _totalBukanBayar) {
      sisa = sisa.replaceAll(k, '');
    }
    if (sisa.contains('total')) return 95;
    if (r.contains('subtotal')) return 50;
    if (low.contains('tagihan')) return 85;
    if (low.contains('nominal')) return 85;
    if (low.contains('jumlah') &&
        !low.contains('item') &&
        !low.contains('barang')) {
      return 50;
    }
    return 0;
  }

  static int _nilai(String s, bool konteksUang) {
    var t = s.replaceAll(RegExp(r'[^0-9.,]'), '');
    // IDR 239,400 terpotong jadi 239,40 / 239,4 / 399,00: ini koma
    // ribuan, bukan sen — lengkapi jadi 239400 / 399000.
    final potong = RegExp(r'^(\d{1,3})[.,](\d{1,2})$').firstMatch(t);
    if (potong != null && konteksUang) {
      final grup = '${potong.group(2)}00'.substring(0, 3);
      t = '${potong.group(1)}$grup';
    } else if (RegExp(r'[.,]\d{2}$').hasMatch(t) &&
        RegExp(r'[.,]').allMatches(t).length >= 2) {
      t = t.substring(0, t.length - 3); // sen: 1.234.567,00
    } else if (RegExp(r'^\d+[.,]\d{2}$').hasMatch(t)) {
      t = t.substring(0, t.length - 3); // desimal polos: 10,00 L
    }
    t = t.replaceAll('.', '').replaceAll(',', '');
    if (t.isEmpty || t.length > 12) return 0;
    return int.tryParse(t) ?? 0;
  }

  /// Angka uang di satu baris: (nilai, posisi).
  static List<(int, int)> _angkaDiBaris(String baris, bool konteksTotal) {
    var s = baris
        .replaceAll(RegExp(r'\b1dr\b', caseSensitive: false), 'IDR')
        .replaceAll(RegExp(r'\bid\s+r\b', caseSensitive: false), 'IDR');
    // OCR membaca 0 sebagai O di tengah angka: 239,4OO.
    for (var k = 0; k < 3; k++) {
      s = s
          .replaceAllMapped(
            RegExp(r'(\d)[Oo](\d)'),
            (m) => '${m.group(1)}0${m.group(2)}',
          )
          .replaceAllMapped(
            RegExp(r'([.,])[Oo](\d)'),
            (m) => '${m.group(1)}0${m.group(2)}',
          )
          .replaceAllMapped(
            RegExp(r'(\d)[Oo](?=$|\s)'),
            (m) => '${m.group(1)}0',
          );
    }
    for (final p in _samarkan) {
      s = s.replaceAll(p, ' ');
    }
    final out = <(int, int)>[];
    for (final m in _angka.allMatches(s)) {
      final adaRp = m.group(1) != null;
      final mentah = m.group(2)!;
      final berformat = mentah.contains('.') || mentah.contains(',');
      final digit = mentah.replaceAll(RegExp(r'[^0-9]'), '');
      final v = _nilai(mentah, adaRp || konteksTotal);
      if (v < 100 || v > 999999999) continue;
      // Angka polos panjang tanpa Rp = rekening/telepon/ID.
      if (!adaRp && !berformat && digit.length >= 8 && !konteksTotal) {
        continue;
      }
      if (!adaRp && !berformat && digit.length >= 10) continue;
      // Tahun polos bukan harga.
      if (!adaRp &&
          !berformat &&
          digit.length == 4 &&
          v >= 2000 &&
          v <= 2099 &&
          !konteksTotal) {
        continue;
      }
      out.add((v, m.start));
    }
    return out;
  }

  /// Angka pertama sesudah label Total TERAKHIR yang bukan
  /// subtotal/diskon/poin — untuk baris gabungan satu baris.
  static int _pilihDiBarisTotal(String low, List<(int, int)> angka) {
    var posKata = -1;
    var dari = 0;
    while (true) {
      final i = low.indexOf('total', dari);
      if (i < 0) break;
      dari = i + 5;
      final sebelum =
          low.substring(i - 4 < 0 ? 0 : i - 4, i).replaceAll(
                RegExp(r'[^a-z]'),
                '',
              );
      if (sebelum.endsWith('sub')) continue;
      final sesudah = _rapat(low.substring(i));
      if (_totalBukanBayar.any((k) => sesudah.startsWith(k))) continue;
      posKata = i;
    }
    if (posKata < 0) {
      for (final k in ['jumlah', 'nominal', 'tagihan', 'grand']) {
        final i = low.indexOf(k);
        if (i >= 0 && (posKata < 0 || i < posKata)) posKata = i;
      }
    }
    if (posKata >= 0) {
      for (final a in angka) {
        if (a.$2 > posKata) return a.$1;
      }
    }
    return angka.last.$1;
  }

  static bool _labelSaja(String low, String asli) {
    if (_angkaDiBaris(asli, true).isNotEmpty) return false;
    if (_skorLabel(low) > 0) return true;
    return low.contains('discount') ||
        low.contains('diskon') ||
        low.contains('tunai') ||
        low.contains('kembali') ||
        low.contains('cash') ||
        low.contains('change') ||
        low.contains('ppn') ||
        low.contains('pajak');
  }

  static int _angkaSaja(String asli) {
    final sisa = asli
        .replaceAll(RegExp(r'rp\.?|idr', caseSensitive: false), '')
        .replaceAll(RegExp(r'[0-9.,\s\-]'), '');
    if (sisa.isNotEmpty) return 0;
    final a = _angkaDiBaris(asli, true);
    return a.isEmpty ? 0 : a.last.$1;
  }

  /// Label tanpa angka: OCR membaca kolom label & kolom angka
  /// terpisah (Sub Total/Discount/Total lalu 404.000/164.600/
  /// 239.400) — selaraskan menurut urutan, Total dapat yang bawah.
  static int _nominalLabelTanpaAngka(List<String> baris, int i) {
    var awal = i, akhir = i, indeks = 0, jumlahLabel = 1;
    for (var j = i - 1, langkah = 0; j >= 0 && langkah < 8; j--, langkah++) {
      final lowJ = _normal(baris[j]);
      if (_noisePinggir(lowJ)) continue;
      if (!_labelSaja(lowJ, baris[j])) break;
      awal = j;
      indeks++;
      jumlahLabel++;
    }
    for (var j = i + 1, langkah = 0;
        j < baris.length && langkah < 8;
        j++, langkah++) {
      final lowJ = _normal(baris[j]);
      if (_noisePinggir(lowJ)) continue;
      if (!_labelSaja(lowJ, baris[j])) break;
      akhir = j;
      jumlahLabel++;
    }
    final angkaRun = <int>[];
    for (var j = akhir + 1, langkah = 0;
        j < baris.length && langkah < 10;
        j++, langkah++) {
      final lowJ = _normal(baris[j]);
      if (_noisePinggir(lowJ)) continue;
      final a = _angkaSaja(baris[j]);
      if (a == 0) break;
      angkaRun.add(a);
    }
    if (jumlahLabel > 1 && angkaRun.length >= jumlahLabel) {
      return angkaRun[indeks];
    }
    if (jumlahLabel == 1 && angkaRun.isNotEmpty) return angkaRun.first;
    if (angkaRun.isNotEmpty && indeks == jumlahLabel - 1) {
      return angkaRun.last;
    }
    for (var j = i + 1, langkah = 0;
        j < baris.length && langkah < 4;
        j++, langkah++) {
      final lowJ = _normal(baris[j]);
      if (_noisePinggir(lowJ)) continue;
      if (_skorLabel(lowJ) > 0 || _diabaikan(lowJ)) continue;
      final aj = _angkaDiBaris(baris[j], true);
      if (aj.isNotEmpty) return aj.last.$1;
    }
    if (i > 0) {
      final sebelum = _angkaSaja(baris[i - 1]);
      if (sebelum > 0) return sebelum;
    }
    return 0;
  }

  static int _tebakTotal(List<String> baris) {
    var terbaik = 0;
    var skorTerbaik = 0;
    var adaLabelSebelumnya = false;
    for (var i = 0; i < baris.length; i++) {
      final low = _normal(baris[i]);
      if (_noisePinggir(low)) continue;
      final skor = _skorLabel(low);
      if (low.contains('discount') || low.contains('diskon')) {
        adaLabelSebelumnya = true;
      }
      if (skor == 0) continue;
      if (skor < 95 && _diabaikan(low)) continue;
      // "Total" polos sesudah subtotal/diskon = total final paling
      // bawah, menang atas label total yang lebih awal.
      final skorEfektif = (skor == 95 && adaLabelSebelumnya) ? 102 : skor;
      adaLabelSebelumnya = true;
      final angka = _angkaDiBaris(baris[i], true);
      final v = angka.isNotEmpty
          ? _pilihDiBarisTotal(low, angka)
          : _nominalLabelTanpaAngka(baris, i);
      // Skor sama: yang terakhir yang final (sesudah diskon).
      if (v > 0 && skorEfektif >= skorTerbaik) {
        skorTerbaik = skorEfektif;
        terbaik = v;
      }
    }
    if (terbaik > 0) return terbaik;
    // Tanpa label total: angka uang terbesar yang masuk akal;
    // di bawah Rp1.000 hampir pasti potongan angka, kosongkan.
    var terbesar = 0;
    for (final b in baris) {
      final low = _normal(b);
      if (_noisePinggir(low) || _diabaikan(low)) continue;
      if (low.contains('bayar') || low.contains('dibayar')) continue;
      for (final a in _angkaDiBaris(b, false)) {
        if (a.$1 > terbesar && a.$1 <= 50000000) terbesar = a.$1;
      }
    }
    return terbesar >= 1000 ? terbesar : 0;
  }

  static DateTime? _tebakTanggal(String teks) {
    DateTime? buat(int y, int mo, int d) {
      if (y < 2020 || y > 2100 || mo < 1 || mo > 12 || d < 1 || d > 31) {
        return null;
      }
      return DateTime(y, mo, d);
    }

    final iso =
        RegExp(r'\b(20\d{2})[/\-.](\d{1,2})[/\-.](\d{1,2})\b')
            .firstMatch(teks);
    if (iso != null) {
      final f = buat(int.parse(iso.group(1)!), int.parse(iso.group(2)!),
          int.parse(iso.group(3)!));
      if (f != null) return f;
    }
    final nama = RegExp(
      r'\b(\d{1,2})\s+(januari|februari|maret|april|mei|juni|juli|'
      r'agustus|september|oktober|november|desember|jan|feb|mar|apr|'
      r'jun|jul|agu|ags|sep|okt|nov|des)\.?\s+(20\d{2})\b',
      caseSensitive: false,
    ).firstMatch(teks);
    if (nama != null) {
      const bulan = [
        'jan', 'feb', 'mar', 'apr', 'mei', 'jun',
        'jul', 'agu', 'sep', 'okt', 'nov', 'des',
      ];
      final n = nama.group(2)!.toLowerCase();
      var mo = 0;
      for (var i = 0; i < bulan.length; i++) {
        if (n.startsWith(bulan[i])) mo = i + 1;
      }
      if (n.startsWith('ags')) mo = 8;
      final f =
          buat(int.parse(nama.group(3)!), mo, int.parse(nama.group(1)!));
      if (f != null) return f;
    }
    for (final m in RegExp(r'\b(\d{1,2})[/\-.](\d{1,2})[/\-.](\d{2,4})\b')
        .allMatches(teks)) {
      final d = int.parse(m.group(1)!);
      final mo = int.parse(m.group(2)!);
      var y = int.parse(m.group(3)!);
      if (y < 100) y += 2000;
      final f = buat(y, mo, d) ?? buat(y, d, mo);
      if (f != null) return f;
    }
    return null;
  }

  static String? _tebakKategori(String low) {
    bool ada(List<String> kata) => kata.any((k) => low.contains(k));
    if (ada(['bensin', 'pertalite', 'pertamax', 'solar', 'spbu',
        'pertamina'])) {
      return 'beli bensin';
    }
    if (ada(['parkir', 'parking'])) return 'bayar parkir';
    if (ada(['indomaret', 'alfamart', 'alfamidi', 'supermarket',
        'shopee', 'tokopedia', 'lazada', 'miniso', 'ace hardware',
        'casebang', 'case bang', 'imagisnap'])) {
      return 'Belanja';
    }
    if (ada(['kopi', 'coffee', 'resto', 'restaurant', 'warung',
        'makan', 'nasi', 'ayam', 'bakso', 'mie', 'roti', 'bakery',
        'cafe', 'kafe', 'mcdonald', 'kfc', 'pizza', 'burger',
        'sushi', 'teh', 'jus'])) {
      return 'Makan & Minum';
    }
    if (ada(['mart', 'toko', 'belanja'])) return 'Belanja';
    return null;
  }

  static String _tebakToko(List<String> baris) {
    for (final b in baris) {
      final low = _normal(b);
      if (_noisePinggir(low)) continue;
      if (low.contains('struk') ||
          low.contains('receipt') ||
          low.contains('kasir') ||
          low.contains('telp') ||
          low.contains('telepon') ||
          low.contains('bukti') ||
          low.contains('alamat') ||
          low.contains('order id') ||
          low.contains('inv id') ||
          low.contains('sales') ||
          low.contains('customer') ||
          low.contains('date') ||
          low.contains('time') ||
          low.contains('idr') ||
          low.contains('item qty') ||
          low.contains('sub total') ||
          low.contains('discount')) {
        continue;
      }
      if (b.replaceAll(RegExp(r'[^A-Za-z]'), '').length < 3) continue;
      return b.length > 40 ? b.substring(0, 40).trim() : b;
    }
    return '';
  }

  static HasilScan parse(String teks) {
    final h = HasilScan();
    final baris = teks
        .split(RegExp(r'\r?\n'))
        .map((b) => b.trim())
        .where((b) => b.isNotEmpty)
        .toList();
    if (baris.isEmpty) return h;
    h.toko = _tebakToko(baris);
    h.total = _tebakTotal(baris);
    h.tanggal = _tebakTanggal(teks);
    h.kategori = _tebakKategori(teks.toLowerCase());
    return h;
  }
}

// ---------------------------------------------------------------- aplikasi
class GreenWalletApp extends StatelessWidget {
  const GreenWalletApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Green Wallet',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: _hijau),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: _hijau,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const Beranda(),
    );
  }
}

class Beranda extends StatefulWidget {
  const Beranda({super.key});

  @override
  State<Beranda> createState() => _BerandaState();
}

class _BerandaState extends State<Beranda> {
  DateTime _bulan = DateTime(DateTime.now().year, DateTime.now().month);
  List<Transaksi> _daftar = [];
  bool _memuat = true;

  @override
  void initState() {
    super.initState();
    _muat();
  }

  Future<void> _muat() async {
    final d = await Db.sebulan(_bulan);
    if (!mounted) return;
    setState(() {
      _daftar = d;
      _memuat = false;
    });
  }

  void _geserBulan(int delta) {
    setState(() {
      _bulan = DateTime(_bulan.year, _bulan.month + delta);
      _memuat = true;
    });
    _muat();
  }

  int get _pemasukan =>
      _daftar.where((t) => t.masuk).fold(0, (s, t) => s + t.jumlah);
  int get _pengeluaran =>
      _daftar.where((t) => !t.masuk).fold(0, (s, t) => s + t.jumlah);
  int get _sisa => _pemasukan - _pengeluaran;

  Future<void> _bukaFormulir({Transaksi? awal, String? jenis}) async {
    final hasil = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => Formulir(
        awal: awal ??
            Transaksi(
              jenis: jenis ?? 'pengeluaran',
              jumlah: 0,
              kategori: (jenis == 'pemasukan'
                      ? sumberPemasukan
                      : kategoriPengeluaran)
                  .first,
              catatan: '',
              tanggal: DateTime.now(),
            ),
      ),
    );
    if (hasil == true) _muat();
  }

  Future<void> _scanStruk() async {
    final sumber = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera),
              title: const Text('Foto struk pakai kamera'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: const Text('Pilih dari galeri'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );
    if (sumber == null || !mounted) return;

    // Foto resolusi tinggi: struk kecil di frame bikin Total bawah
    // tidak terbaca (kasus hasil scan cuma Rp399).
    final foto = await ImagePicker().pickImage(
      source: sumber,
      maxWidth: 3200,
      maxHeight: 3200,
      imageQuality: 95,
    );
    if (foto == null || !mounted) return;

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Expanded(child: Text('Membaca struk…')),
          ],
        ),
      ),
    );

    HasilScan hasil;
    try {
      hasil = await _ocr(File(foto.path));
    } catch (_) {
      hasil = HasilScan();
    }
    if (!mounted) return;
    Navigator.pop(context); // tutup dialog memuat

    // Selalu konfirmasi dulu di formulir, tidak langsung simpan.
    await _bukaFormulir(
      awal: Transaksi(
        jenis: 'pengeluaran',
        jumlah: hasil.total,
        kategori: hasil.kategori ?? kategoriPengeluaran.first,
        catatan: hasil.toko,
        tanggal: hasil.tanggal ?? DateTime.now(),
      ),
    );
  }

  /// OCR foto resolusi tinggi, baris diurutkan atas→bawah supaya
  /// parser mengambil Total paling bawah struk.
  Future<HasilScan> _ocr(File berkas) async {
    final recognizer =
        TextRecognizer(script: TextRecognitionScript.latin);
    try {
      Future<String> baca(String path) async {
        final r = await recognizer
            .processImage(InputImage.fromFilePath(path));
        // Urutkan baris atas→bawah, kiri→kanan dari kotak OCR,
        // supaya Total paling bawah tetap paling bawah.
        final baris = <(double, double, String)>[];
        for (final blok in r.blocks) {
          for (final l in blok.lines) {
            baris.add((l.boundingBox.top, l.boundingBox.left, l.text));
          }
        }
        baris.sort((a, b) {
          final dy = a.$1.compareTo(b.$1);
          return dy != 0 ? dy : a.$2.compareTo(b.$2);
        });
        return baris.map((b) => b.$3).join('\n');
      }

      final teks = await baca(berkas.path);
      return StrukParser.parse(teks);
    } finally {
      await recognizer.close();
    }
  }

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Green Wallet'),
        actions: [
          IconButton(
            icon: const Icon(Icons.receipt_long),
            tooltip: 'Scan struk',
            onPressed: _scanStruk,
          ),
        ],
      ),
      body: _memuat
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.chevron_left),
                      onPressed: () => _geserBulan(-1),
                    ),
                    Text(labelBulan(_bulan),
                        style: tema.textTheme.titleMedium),
                    IconButton(
                      icon: const Icon(Icons.chevron_right),
                      onPressed: () => _geserBulan(1),
                    ),
                  ],
                ),
                Card(
                  color: _hijauGelap,
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Sisa uang',
                            style: TextStyle(color: Colors.white70)),
                        Text(
                          rp(_sisa),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 32,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: _Ringkas(
                                label: 'Pemasukan',
                                nilai: rp(_pemasukan),
                                ikon: Icons.arrow_downward,
                              ),
                            ),
                            Expanded(
                              child: _Ringkas(
                                label: 'Pengeluaran',
                                nilai: rp(_pengeluaran),
                                ikon: Icons.arrow_upward,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () =>
                            _bukaFormulir(jenis: 'pemasukan'),
                        icon: const Icon(Icons.add),
                        label: const Text('Pemasukan'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () =>
                            _bukaFormulir(jenis: 'pengeluaran'),
                        icon: const Icon(Icons.remove),
                        label: const Text('Pengeluaran'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _scanStruk,
                  icon: const Icon(Icons.document_scanner),
                  label: const Text('Scan struk'),
                ),
                const SizedBox(height: 20),
                Text('Rincian', style: tema.textTheme.titleMedium),
                const SizedBox(height: 8),
                if (_daftar.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 32),
                    child: Center(
                      child: Text('Belum ada transaksi bulan ini.'),
                    ),
                  )
                else
                  for (final t in _daftar)
                    Card(
                      child: ListTile(
                        leading: CircleAvatar(
                          backgroundColor: t.masuk
                              ? _hijau.withValues(alpha: 0.15)
                              : _merah.withValues(alpha: 0.12),
                          child: Icon(
                            t.masuk
                                ? Icons.arrow_downward
                                : Icons.arrow_upward,
                            color: t.masuk ? _hijau : _merah,
                          ),
                        ),
                        title: Text(
                            t.catatan.isEmpty ? t.kategori : t.catatan),
                        subtitle: Text(
                            '${t.kategori} • ${labelTanggal(t.tanggal)}'),
                        trailing: Text(
                          '${t.masuk ? '+' : '-'}${rp(t.jumlah)}',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: t.masuk ? _hijau : _merah,
                          ),
                        ),
                        onTap: () => _bukaFormulir(awal: t),
                      ),
                    ),
              ],
            ),
    );
  }
}

class _Ringkas extends StatelessWidget {
  const _Ringkas({
    required this.label,
    required this.nilai,
    required this.ikon,
  });

  final String label;
  final String nilai;
  final IconData ikon;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(ikon, size: 16, color: Colors.white70),
            const SizedBox(width: 4),
            Text(label, style: const TextStyle(color: Colors.white70)),
          ],
        ),
        Text(
          nilai,
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- formulir
class Formulir extends StatefulWidget {
  const Formulir({super.key, required this.awal});

  final Transaksi awal;

  @override
  State<Formulir> createState() => _FormulirState();
}

class _FormulirState extends State<Formulir> {
  late String _jenis;
  late String _kategori;
  late DateTime _tanggal;
  late final TextEditingController _jumlah;
  late final TextEditingController _catatan;

  @override
  void initState() {
    super.initState();
    _jenis = widget.awal.jenis;
    _kategori = widget.awal.kategori;
    _tanggal = widget.awal.tanggal;
    _jumlah = TextEditingController(
      text: widget.awal.jumlah > 0 ? '${widget.awal.jumlah}' : '',
    );
    _catatan = TextEditingController(text: widget.awal.catatan);
  }

  @override
  void dispose() {
    _jumlah.dispose();
    _catatan.dispose();
    super.dispose();
  }

  List<String> get _pilihan =>
      _jenis == 'pemasukan' ? sumberPemasukan : kategoriPengeluaran;

  Future<void> _simpan() async {
    final jumlah =
        int.tryParse(_jumlah.text.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
    if (jumlah <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Isi nominalnya dulu ya.')),
      );
      return;
    }
    await Db.simpan(Transaksi(
      id: widget.awal.id,
      jenis: _jenis,
      jumlah: jumlah,
      kategori: _kategori,
      catatan: _catatan.text.trim(),
      tanggal: _tanggal,
    ));
    if (mounted) Navigator.pop(context, true);
  }

  Future<void> _hapus() async {
    if (widget.awal.id == null) return;
    await Db.hapus(widget.awal.id!);
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        4,
        20,
        MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(
                  value: 'pengeluaran', label: Text('Pengeluaran')),
              ButtonSegment(value: 'pemasukan', label: Text('Pemasukan')),
            ],
            selected: {_jenis},
            onSelectionChanged: (s) => setState(() {
              _jenis = s.first;
              if (!_pilihan.contains(_kategori)) {
                _kategori = _pilihan.first;
              }
            }),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _jumlah,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'Nominal (Rp)',
              prefixText: 'Rp ',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue:
                _pilihan.contains(_kategori) ? _kategori : _pilihan.first,
            decoration: InputDecoration(
              labelText:
                  _jenis == 'pemasukan' ? 'Sumber' : 'Kategori',
              border: const OutlineInputBorder(),
            ),
            items: _pilihan
                .map((k) => DropdownMenuItem(value: k, child: Text(k)))
                .toList(),
            onChanged: (v) => setState(() => _kategori = v!),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _catatan,
            decoration: const InputDecoration(
              labelText: 'Catatan (nama toko / keterangan)',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: () async {
              final d = await showDatePicker(
                context: context,
                initialDate: _tanggal,
                firstDate: DateTime(2020),
                lastDate: DateTime(2100),
              );
              if (d != null) setState(() => _tanggal = d);
            },
            icon: const Icon(Icons.calendar_month),
            label: Text(labelTanggal(_tanggal)),
          ),
          const SizedBox(height: 16),
          FilledButton(onPressed: _simpan, child: const Text('Simpan')),
          if (widget.awal.id != null)
            TextButton(
              onPressed: _hapus,
              child: const Text('Hapus transaksi',
                  style: TextStyle(color: _merah)),
            ),
        ],
      ),
    );
  }
}
