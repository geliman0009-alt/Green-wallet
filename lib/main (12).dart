// Green Wallet — catatan pengeluaran & pemasukan + scan struk.
// Satu file: tempel ke lib/main.dart proyek Flutter.
// Paket: sqflite, path_provider, image_picker,
//        google_mlkit_text_recognition,
//        firebase_core, firebase_auth, google_sign_in,
//        cloud_firestore, google_mlkit_barcode_scanning,
//        flutter_local_notifications, timezone, local_auth, crypto
// Login Google (Gmail) + sinkron cloud per akun (Firestore
// users/{uid}/...). Data lokal SQLite tetap cache offline.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';
import 'package:local_auth/local_auth.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:google_sign_in/google_sign_in.dart';
import 'package:google_mlkit_barcode_scanning/google_mlkit_barcode_scanning.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await Firebase.initializeApp();
  } catch (_) {
    // google-services.json belum terpasang: aplikasi tetap jalan
    // mode tamu/offline, tombol login menampilkan pesan jelas.
    Cloud.siap = false;
  }
  await Pengingat.inisialisasi();
  runApp(const GreenWalletApp());
}

// Tema mockup Green Wallet: dark green premium, kartu hijau tua
// membulat besar bertepi mint tipis, aksen hijau terang, teks
// putih kehijauan. Mode terang pasangan premium-nya: latar mint
// sangat muda, kartu putih, teks hijau tua pekat.
const _hijau = Color(0xFF2BE36B); // aksen terang mockup
const _hijauGelap = Color(0xFF0B6B3A);
const _mint = Color(0xFF8FF5B6);
const _merah = Color(0xFFFF6B5E);
const _latarTerang = Color(0xFFE8F5ED);
const _kartuTerang = Color(0xFFFFFFFF);
const _teksTerang = Color(0xFF0A2E1F);
const _latarGelap = Color(0xFF041F16);
const _kartuGelap = Color(0xFF0C3828);
const _teksGelap = Color(0xFFF2FFF7);

/// Semua nominal internal disimpan sebagai SEN (1 rupiah = 100 sen)
/// supaya desimal seperti ,50 tidak hilang saat disimpan/disinkron.
/// Data lama (rupiah bulat) dimigrasi x100 di Db versi 5; cloud lama
/// tanpa field jumlah_sen dibaca sebagai rupiah bulat lalu x100.
const _maksSen = 100000000000000; // Rp1.000.000.000.000,00

String _grupRibuan(String digit) {
  final bersih = digit.replaceFirst(RegExp(r'^0+(?=\d)'), '');
  final b = StringBuffer();
  for (var i = 0; i < bersih.length; i++) {
    if (i > 0 && (bersih.length - i) % 3 == 0) b.write('.');
    b.write(bersih[i]);
  }
  return b.toString();
}

/// 205565500000 sen -> "2.055.655.000"; 123450 sen -> "1.234,50".
String formatNominalSen(int sen) {
  final negatif = sen < 0;
  final absSen = sen.abs();
  final utuh = _grupRibuan('${absSen ~/ 100}');
  final sisa = absSen % 100;
  final desimal =
      sisa == 0 ? '' : ',${sisa.toString().padLeft(2, '0')}';
  return '${negatif ? '-' : ''}$utuh$desimal';
}

String rp(int sen) =>
    sen < 0 ? '-Rp ${formatNominalSen(-sen)}' : 'Rp ${formatNominalSen(sen)}';

/// Mode privasi: nominal disembunyikan di semua layar tampilan
/// (Beranda, Riwayat, Diagram, Detail Kategori, Pengaturan).
/// Bawaan TERSEMBUNYI; pilihan pengguna disimpan lokal + cloud
/// per akun (kunci 'nominal_tersembunyi'). Data tidak berubah,
/// hanya tampilannya. Formulir tambah/edit & dialog anggaran
/// tetap menampilkan angka yang sedang diketik pengguna sendiri.
final ValueNotifier<bool> nominalTersembunyi = ValueNotifier<bool>(true);

const String nominalTopeng = 'Rp \u2022\u2022\u2022\u2022';

/// rp() yang menghormati mode privasi. Widget yang memakainya
/// wajib dibungkus ValueListenableBuilder(nominalTersembunyi)
/// supaya ikut berganti saat mata diketuk.
String rpTampil(int sen) =>
    nominalTersembunyi.value ? nominalTopeng : rp(sen);

/// Persentase juga disembunyikan: persen membocorkan perbandingan
/// nominal walau angkanya sendiri tertutup.
String persenTampil(double persen, {int desimal = 0}) =>
    nominalTersembunyi.value
        ? '\u2022\u2022%'
        : '${persen.toStringAsFixed(desimal)}%';

/// Parse teks Indonesia: titik = ribuan, koma = desimal (maks 2 digit).
/// "2.055.655.000" -> 205565500000 sen; "1.234,5" -> 123450 sen.
int? parseNominalSen(String teks) {
  var t = teks.trim().replaceAll(RegExp(r'^rp\s*', caseSensitive: false), '');
  t = t.replaceAll(' ', '');
  if (t.isEmpty) return null;
  final bagian = t.split(',');
  if (bagian.length > 2) return null;
  final digitUtuh = bagian[0].replaceAll('.', '');
  if (digitUtuh.isEmpty && bagian.length == 1) return null;
  if (digitUtuh.isNotEmpty && !RegExp(r'^\d+$').hasMatch(digitUtuh)) {
    return null;
  }
  var desimal = '';
  if (bagian.length == 2) {
    desimal = bagian[1];
    if (desimal.length > 2 || !RegExp(r'^\d*$').hasMatch(desimal)) {
      return null;
    }
  }
  final utuh = digitUtuh.isEmpty ? 0 : int.tryParse(digitUtuh);
  if (utuh == null) return null;
  final senDesimal =
      desimal.isEmpty ? 0 : int.parse(desimal.padRight(2, '0'));
  final hasil = utuh * 100 + senDesimal;
  return hasil > _maksSen ? null : hasil;
}

/// Formatter live: mengetik 2055655000 langsung tampil
/// 2.055.655.000; koma desimal dipertahankan (mis. 1.234,50).
class FormatNominalIndonesia extends TextInputFormatter {
  const FormatNominalIndonesia();

  String _signifikan(String t) =>
      t.replaceAll(RegExp(r'[^0-9,]'), '');

  String _formatSignifikan(String sig) {
    if (sig.isEmpty) return '';
    final koma = sig.indexOf(',');
    var utuh = koma < 0 ? sig : sig.substring(0, koma);
    var desimal = koma < 0 ? null : sig.substring(koma + 1);
    desimal = desimal?.replaceAll(',', '');
    if (desimal != null && desimal.length > 2) {
      desimal = desimal.substring(0, 2);
    }
    utuh = utuh.replaceFirst(RegExp(r'^0+(?=\d)'), '');
    if (utuh.length > 13) utuh = utuh.substring(0, 13);
    if (utuh.isEmpty) utuh = '0';
    final grup = _grupRibuan(utuh);
    return desimal == null ? grup : '$grup,$desimal';
  }

  @override
  TextEditingValue formatEditUpdate(
      TextEditingValue lama, TextEditingValue baru) {
    var sig = _signifikan(baru.text);
    final sigLama = _signifikan(lama.text);
    int? targetKursor;
    // Menghapus koma saja diabaikan supaya ,50 tidak berubah
    // menjadi 50 rupiah; hapus digit desimalnya dulu bila perlu.
    if (baru.text.length < lama.text.length &&
        sigLama.contains(',') &&
        !sig.contains(',') &&
        sig == sigLama.replaceAll(',', '')) {
      return lama;
    }
    // Menghapus titik ribuan saja: hapus digit sebelum titik itu,
    // kalau tidak titik akan muncul lagi dan kursor terasa macet.
    if (baru.text.length < lama.text.length && sig == sigLama) {
      var i = 0;
      while (i < baru.text.length &&
          i < lama.text.length &&
          baru.text[i] == lama.text[i]) {
        i++;
      }
      if (i < lama.text.length && lama.text[i] == '.') {
        final sebelum = _signifikan(lama.text.substring(0, i));
        if (sebelum.isNotEmpty) {
          final pos = sebelum.length - 1;
          sig = sig.substring(0, pos) + sig.substring(pos + 1);
          targetKursor = pos;
        }
      }
    }
    // Koma kedua diabaikan; titik manual diabaikan (titik ribuan
    // sudah otomatis), kecuali hasil tempel yang memang berformat.
    final teks = _formatSignifikan(sig);
    if (teks.isEmpty) {
      return const TextEditingValue(
          text: '', selection: TextSelection.collapsed(offset: 0));
    }
    // Posisikan kursor sesudah jumlah digit/koma yang sama seperti
    // sebelum format, supaya kursor tidak melompat saat titik muncul.
    final kursorBaru = baru.selection.baseOffset.clamp(0, baru.text.length);
    var target = targetKursor ??
        _signifikan(baru.text.substring(0, kursorBaru)).length;
    // Koma di awal mendapat angka 0 di depannya pada hasil format.
    if (targetKursor == null && sig.startsWith(',')) target++;
    target = target.clamp(0, _signifikan(teks).length);
    var offset = teks.length;
    var terlihat = 0;
    for (var i = 0; i < teks.length; i++) {
      if (terlihat >= target) {
        offset = i;
        break;
      }
      if (RegExp(r'[0-9,]').hasMatch(teks[i])) terlihat++;
      if (terlihat >= target) {
        offset = i + 1;
        break;
      }
    }
    return TextEditingValue(
      text: teks,
      selection: TextSelection.collapsed(offset: offset),
    );
  }
}

const _namaBulan = [
  'Januari', 'Februari', 'Maret', 'April', 'Mei', 'Juni',
  'Juli', 'Agustus', 'September', 'Oktober', 'November', 'Desember',
];
String labelBulan(DateTime d) => '${_namaBulan[d.month - 1]} ${d.year}';
String labelTanggal(DateTime d) =>
    '${d.day} ${_namaBulan[d.month - 1]} ${d.year}';

const kategoriPengeluaran = [
  'Makanan & Minuman', 'Transportasi', 'Belanja', 'Tagihan',
  'Kesehatan', 'Hiburan', 'Pendidikan', 'Lainnya',
];
const sumberPemasukan = [
  'Gaji', 'Bonus', 'Jualan', 'Transfer Masuk', 'Lainnya',
];

/// Pocket/kategori buatan pengguna, terpisah per jenis transaksi.
class Pocket {
  Pocket({this.id, required this.jenis, required this.nama,
    required this.ikon, required this.warna, this.cloudId,
    this.diubahPada = 0, this.terhapus = false});
  int? id;
  String jenis;
  String nama;
  String ikon;
  int warna;
  String? cloudId;
  int diubahPada;
  bool terhapus;
  Map<String, Object?> toMap() => {
        'id': id, 'jenis': jenis, 'nama': nama, 'ikon': ikon,
        'warna': warna, 'cloud_id': cloudId,
        'diubah_pada': diubahPada, 'terhapus': terhapus ? 1 : 0,
      };
  Map<String, Object?> toCloud() => {
        'jenis': jenis, 'nama': nama, 'ikon': ikon, 'warna': warna,
        'diubah_pada': diubahPada, 'terhapus': terhapus,
      };
  factory Pocket.fromMap(Map<String, Object?> m) => Pocket(
        id: m['id'] as int?, jenis: m['jenis'] as String,
        nama: m['nama'] as String, ikon: m['ikon'] as String,
        warna: m['warna'] as int, cloudId: m['cloud_id'] as String?,
        diubahPada: (m['diubah_pada'] as int?) ?? 0,
        terhapus: ((m['terhapus'] as int?) ?? 0) == 1,
      );
  static Pocket? fromCloudAman(String id, Map<String, dynamic> m) {
    final jenis = m['jenis'], nama = m['nama'], ikon = m['ikon'];
    final warna = m['warna'];
    if (!const {'pengeluaran', 'pemasukan'}.contains(jenis) ||
        nama is! String || nama.trim().isEmpty || nama.length > 40 ||
        ikon is! String || ikon.isEmpty || ikon.length > 30 ||
        warna is! num || warna < 0 || warna > 0xFFFFFFFF) return null;
    return Pocket(jenis: jenis as String, nama: nama.trim(), ikon: ikon,
        warna: warna.toInt(), cloudId: id,
        diubahPada: (m['diubah_pada'] as num?)?.toInt() ?? 0,
        terhapus: m['terhapus'] == true);
  }
}

/// Cache tampilan agar ikon/warna pocket tampil di semua halaman.
List<Pocket> pocketCache = [];
Pocket? cariPocket(String nama, [String? jenis]) {
  for (final p in pocketCache) {
    if (!p.terhapus && p.nama == nama &&
        (jenis == null || p.jenis == jenis)) return p;
  }
  return null;
}

// ---------------------------------------------------------------- model
class Transaksi {
  Transaksi({
    this.id,
    required this.jenis, // 'pengeluaran' | 'pemasukan'
    required this.jumlah,
    required this.kategori,
    required this.catatan,
    required this.tanggal,
    this.rekening = 'Utama',
    this.cloudId,
    this.diubahPada = 0,
    this.terhapus = false,
  });

  int? id;
  String jenis;
  int jumlah;
  String kategori;
  String catatan;
  DateTime tanggal;
  String rekening; // nama rekening (multi rekening)
  String? cloudId; // id dokumen Firestore, null = belum naik cloud
  int diubahPada; // epoch ms, buat menang-kalah saat sinkron
  bool terhapus; // soft-delete supaya hapus ikut tersinkron

  bool get masuk => jenis == 'pemasukan';

  Map<String, Object?> toMap() => {
        'id': id,
        'jenis': jenis,
        'jumlah': jumlah,
        'kategori': kategori,
        'catatan': catatan,
        'tanggal': tanggal.toIso8601String().substring(0, 10),
        'rekening': rekening,
        'cloud_id': cloudId,
        'diubah_pada': diubahPada,
        'terhapus': terhapus ? 1 : 0,
      };

  Map<String, Object?> toCloud() => {
        'jenis': jenis,
        // jumlah = rupiah bulat terdekat (kompatibel aplikasi lama),
        // jumlah_sen = nilai persis termasuk desimal ,50.
        'jumlah': math.max(1, (jumlah + 50) ~/ 100),
        'jumlah_sen': jumlah,
        'kategori': kategori,
        'catatan': catatan,
        'tanggal': tanggal.toIso8601String().substring(0, 10),
        'rekening': rekening,
        'diubah_pada': diubahPada,
        'terhapus': terhapus,
      };

  factory Transaksi.fromMap(Map<String, Object?> m) => Transaksi(
        id: m['id'] as int?,
        jenis: m['jenis'] as String,
        jumlah: m['jumlah'] as int,
        kategori: m['kategori'] as String,
        catatan: (m['catatan'] as String?) ?? '',
        tanggal: DateTime.parse(m['tanggal'] as String),
        rekening: (m['rekening'] as String?)?.trim().isNotEmpty == true
            ? m['rekening'] as String
            : 'Utama',
        cloudId: m['cloud_id'] as String?,
        diubahPada: (m['diubah_pada'] as int?) ?? 0,
        terhapus: ((m['terhapus'] as int?) ?? 0) == 1,
      );

  static Transaksi? fromCloudAman(String id, Map<String, dynamic> m) {
    final jenis = m['jenis'];
    final jumlahSen = m['jumlah_sen'];
    final jumlah = m['jumlah'];
    final kategori = m['kategori'];
    final tanggal = DateTime.tryParse('${m['tanggal']}');
    if (jenis is! String ||
        !const {'pengeluaran', 'pemasukan'}.contains(jenis) ||
        jumlah is! num ||
        jumlah <= 0 ||
        jumlah > 1000000000000 ||
        (jumlahSen != null &&
            (jumlahSen is! num ||
                jumlahSen <= 0 ||
                jumlahSen > _maksSen)) ||
        kategori is! String ||
        kategori.isEmpty ||
        kategori.length > 80 ||
        tanggal == null) {
      return null; // dokumen rusak/asing dilewati, sinkron tidak mati
    }
    return Transaksi(
      jenis: jenis,
      // Cloud lama belum punya jumlah_sen: jumlah masih rupiah bulat.
      jumlah: jumlahSen is num ? jumlahSen.toInt() : jumlah.toInt() * 100,
      kategori: kategori,
      catatan: '${m['catatan'] ?? ''}'.substring(
          0, math.min(500, '${m['catatan'] ?? ''}'.length)),
      tanggal: tanggal,
      rekening: m['rekening'] is String &&
              (m['rekening'] as String).trim().isNotEmpty
          ? (m['rekening'] as String).trim().substring(
              0, math.min(40, (m['rekening'] as String).trim().length))
          : 'Utama',
      cloudId: id,
      diubahPada: (m['diubah_pada'] as num?)?.toInt() ?? 0,
      terhapus: m['terhapus'] == true,
    );
  }
}

// ---------------------------------------------------------------- database


// ------------------------------------------------- baca notifikasi HP
/// Deteksi transaksi dari notifikasi bank/e-wallet.
///
/// PRIVASI: layanan Android (NotificationListenerService) hanya
/// meneruskan notifikasi dari daftar aplikasi keuangan di bawah,
/// hanya bila fitur dinyalakan pengguna DAN izin akses notifikasi
/// diaktifkan manual di Pengaturan HP. Isi mentah antrean hanya
/// tersimpan lokal di HP (maks 50, kedaluwarsa 7 hari), tidak
/// pernah dikirim ke cloud. Hasil parse TIDAK disimpan otomatis:
/// pengguna wajib memeriksa dan menekan Simpan sendiri.
const _saluranNotif = MethodChannel('green_wallet/notifikasi_transaksi');

const aplikasiKeuangan = <String, String>{
  'com.bca': 'BCA mobile',
  'com.bca.mybca.omni.android': 'myBCA',
  'id.co.bri.brimo': 'BRImo',
  'id.bmri.livin': "Livin' by Mandiri",
  'id.co.bni.wondr': 'wondr by BNI',
  'src.com.bni': 'BNI Mobile',
  'id.co.bsi.mobile': 'BSI Mobile',
  'com.btpn.dc': 'Jenius',
  'com.bcadigital.blu': 'blu by BCA Digital',
  'id.co.seabank.digitalbank': 'SeaBank',
  'com.jago.digitalBanking': 'Bank Jago',
  'com.alloapp.yump': 'Allo Bank',
  'id.dana': 'DANA',
  'ovo.id': 'OVO',
  'com.gojek.gopay': 'GoPay',
  'com.gojek.app': 'Gojek/GoPay',
  'com.shopeepay.id': 'ShopeePay',
  'com.shopee.id': 'Shopee/ShopeePay',
  'com.telkom.mwallet': 'LinkAja',
  'id.flip': 'Flip',
  'com.kredivo.android': 'Kredivo',
  'com.akulaku.android': 'Akulaku',
};

class NotifMasuk {
  NotifMasuk({required this.id, required this.paket, required this.app,
    required this.judul, required this.isi, required this.waktu});
  final String id;
  final String paket;
  final String app;
  final String judul;
  final String isi;
  final DateTime waktu;
  String get teks => '$judul. $isi'.trim();
}

class DrafNotif {
  DrafNotif({required this.notif, required this.jenis,
    required this.jumlah, required this.kategori,
    required this.merchant, required this.catatan});
  final NotifMasuk notif;
  String jenis;
  final int jumlah; // sen
  String kategori;
  final String merchant;
  final String catatan;
  Transaksi keTransaksi() => Transaksi(
        jenis: jenis, jumlah: jumlah, kategori: kategori,
        catatan: catatan, tanggal: notif.waktu);
}

/// Parser notifikasi transaksi Indonesia. Mengembalikan null bila
/// bukan transaksi yang jelas (OTP, promo, info saldo, arah tidak
/// jelas) supaya tidak mengotori antrean konfirmasi.
class ParserNotif {
  static final _otpPromo = RegExp(
      r'\b(otp|kode verifikasi|kode rahasia|jangan (bagikan|berikan)|'
      r'promo|diskon|cashback hingga|voucher|hadiah|undian|'
      r'pinjaman|limit kredit|tawaran)\b',
      caseSensitive: false);
  static final _masuk = RegExp(
      r'(diterima|masuk ke|kredit|dana masuk|transfer masuk|'
      r'top ?up (berhasil|sukses)|isi saldo|refund|pengembalian dana|'
      r'gaji|salary|thr|bonus masuk|cashback diterima|'
      r'saldo bertambah|bertambah sebesar)',
      caseSensitive: false);
  static final _keluar = RegExp(
      r'(pembayaran|berhasil bayar|bayar|debet|debit|'
      r'transfer ke|kirim uang|mengirim|tarik tunai|penarikan|'
      r'qris|pembelian|belanja|top ?up (ke|dari)|isi pulsa|'
      r'saldo berkurang|berkurang sebesar|transaksi berhasil)',
      caseSensitive: false);

  /// "50.000" / "50,000" / "50.000,00" / "50000" -> sen.
  static int? _keSen(String mentah) {
    var t = mentah.trim();
    // Desimal sen di ekor: ,00 atau .00 sesudah grup ribuan.
    final des = RegExp(r'^(.*)[.,](\d{2})$').firstMatch(t);
    var sen = 0;
    if (des != null && RegExp(r'[.,]\d{3}').hasMatch(des.group(1)!)) {
      sen = int.parse(des.group(2)!);
      t = des.group(1)!;
    }
    final digit = t.replaceAll(RegExp(r'[.,]'), '');
    if (!RegExp(r'^\d+$').hasMatch(digit)) return null;
    final rupiah = int.tryParse(digit);
    if (rupiah == null || rupiah <= 0) return null;
    final hasil = rupiah * 100 + sen;
    return hasil > _maksSen ? null : hasil;
  }

  static int? _nominal(String teks) {
    final pola = RegExp(
        r'(?:rp|idr)\s*([0-9]{1,3}(?:[.,][0-9]{3})+(?:[.,][0-9]{2})?|'
        r'[0-9]+(?:[.,][0-9]{2})?)',
        caseSensitive: false);
    int? pilihan;
    for (final m in pola.allMatches(teks)) {
      final sebelum = teks
          .substring(math.max(0, m.start - 28), m.start)
          .toLowerCase();
      // Lewati nominal saldo/sisa, itu bukan nominal transaksi.
      if (RegExp(r'(saldo|sisa|balance)\D{0,14}$').hasMatch(sebelum)) {
        continue;
      }
      pilihan ??= _keSen(m.group(1)!);
      if (pilihan != null) return pilihan;
    }
    return null;
  }

  static String _merchant(String teks, String app) {
    final pola = [
      RegExp(r'(?:ke|di|dari|merchant|tujuan|penerima|pengirim|untuk)\s*[:\-]?\s*'
          r'([A-Za-z0-9&.\- ]{3,40}?)(?=\s+(?:sebesar|rp|idr|pada|tanggal|berhasil|sukses|saldo|ref|no\.|dengan)\b|[.,;|]|$)',
          caseSensitive: false),
    ];
    for (final p in pola) {
      final m = p.firstMatch(teks);
      if (m != null) {
        final nama = m.group(1)!.trim().replaceAll(RegExp(r'\s+'), ' ');
        if (nama.length >= 3 &&
            !RegExp(r'^(rekening|saldo|akun|anda|kamu)$',
                    caseSensitive: false)
                .hasMatch(nama)) {
          return nama;
        }
      }
    }
    return app;
  }

  static String _kategori(String teks, String jenis) {
    final t = teks.toLowerCase();
    bool ada(List<String> k) => k.any(t.contains);
    if (jenis == 'pemasukan') {
      if (ada(['gaji', 'salary', 'thr'])) return 'Gaji';
      if (ada(['bonus', 'cashback', 'refund'])) return 'Bonus';
      if (ada(['transfer', 'diterima', 'kiriman'])) {
        return 'Transfer Masuk';
      }
      return 'Lainnya';
    }
    if (ada(['makan', 'resto', 'kopi', 'coffee', 'gofood', 'grabfood',
        'shopeefood', 'kuliner', 'warung', 'cafe', 'kafe'])) {
      return 'Makanan & Minuman';
    }
    if (ada(['grab', 'gojek', 'ojek', 'pertamina', 'bensin', 'bbm',
        'parkir', 'tol ', 'kai', 'tiket', 'transport'])) {
      return 'Transportasi';
    }
    if (ada(['pln', 'listrik', 'pdam', 'internet', 'wifi', 'pulsa',
        'bpjs', 'tagihan', 'token'])) {
      return 'Tagihan';
    }
    if (ada(['apotek', 'klinik', 'rumah sakit', 'dokter', 'obat'])) {
      return 'Kesehatan';
    }
    if (ada(['shopee', 'tokopedia', 'lazada', 'belanja', 'toko'])) {
      return 'Belanja';
    }
    if (ada(['sekolah', 'kuliah', 'kursus', 'spp'])) return 'Pendidikan';
    if (ada(['bioskop', 'film', 'game', 'netflix', 'spotify'])) {
      return 'Hiburan';
    }
    return 'Lainnya';
  }

  static DrafNotif? parse(NotifMasuk n) {
    final teks = n.teks;
    if (_otpPromo.hasMatch(teks)) return null;
    final jumlah = _nominal(teks);
    if (jumlah == null || jumlah < 100) return null; // < Rp1 abaikan
    final masuk = _masuk.hasMatch(teks);
    final keluar = _keluar.hasMatch(teks);
    if (!masuk && !keluar) return null;
    // "top up" dari sisi bank = keluar, dari e-wallet = masuk:
    // kata masuk/keluar lain yang menentukan; bila dua-duanya ada,
    // utamakan frasa yang muncul lebih dulu di teks.
    String jenis;
    if (masuk && keluar) {
      jenis = _masuk.firstMatch(teks)!.start <=
              _keluar.firstMatch(teks)!.start
          ? 'pemasukan'
          : 'pengeluaran';
    } else {
      jenis = masuk ? 'pemasukan' : 'pengeluaran';
    }
    final merchant = _merchant(teks, n.app);
    return DrafNotif(
      notif: n,
      jenis: jenis,
      jumlah: jumlah,
      kategori: _kategori(teks, jenis),
      merchant: merchant,
      catatan: '$merchant (${n.app})',
    );
  }
}

/// Jembatan ke layanan Android. Semua gagal-aman: di perangkat/
/// build tanpa layanan, fitur tampil mati, aplikasi tetap jalan.
class BacaNotif {
  static Future<({bool izin, bool aktif})> status() async {
    try {
      final r = await _saluranNotif.invokeMapMethod<String, dynamic>(
          'status');
      return (
        izin: r?['izin'] == true,
        aktif: r?['aktif'] == true,
      );
    } catch (_) {
      return (izin: false, aktif: false);
    }
  }

  static Future<void> aturAktif(bool aktif) async {
    try {
      await _saluranNotif.invokeMethod('aturAktif', {'aktif': aktif});
    } catch (_) {}
  }

  static Future<void> bukaPengaturanAkses() async {
    try {
      await _saluranNotif.invokeMethod('bukaPengaturan');
    } catch (_) {}
  }

  static Future<List<NotifMasuk>> ambilAntrean() async {
    try {
      final mentah =
          await _saluranNotif.invokeMethod<String>('ambilAntrean');
      if (mentah == null || mentah.isEmpty) return [];
      final daftar = jsonDecode(mentah) as List<dynamic>;
      final batas = DateTime.now().subtract(const Duration(days: 7));
      return daftar
          .whereType<Map<String, dynamic>>()
          .map((m) => NotifMasuk(
                id: '${m['id'] ?? ''}',
                paket: '${m['paket'] ?? ''}',
                app: aplikasiKeuangan['${m['paket']}'] ??
                    '${m['app'] ?? 'Aplikasi keuangan'}',
                judul: '${m['judul'] ?? ''}',
                isi: '${m['isi'] ?? ''}',
                waktu: DateTime.fromMillisecondsSinceEpoch(
                    (m['waktu'] as num?)?.toInt() ?? 0),
              ))
          .where((n) =>
              n.id.isNotEmpty &&
              aplikasiKeuangan.containsKey(n.paket) &&
              n.waktu.isAfter(batas))
          .toList()
        ..sort((a, b) => b.waktu.compareTo(a.waktu));
    } catch (_) {
      return [];
    }
  }

  static Future<void> hapus(String id) async {
    try {
      await _saluranNotif.invokeMethod('hapus', {'id': id});
    } catch (_) {}
  }

  static Future<void> kosongkan() async {
    try {
      await _saluranNotif.invokeMethod('kosongkan');
    } catch (_) {}
  }
}

// ---------------------------------------------------------------- pengingat
/// Notifikasi lokal beneran (bukan toggle pajangan): pengingat
/// harian catat pengeluaran + peringatan anggaran bulan ini.
/// Jadwal inexactAllowWhileIdle: tidak butuh izin alarm persis,
/// Android boleh menggeser beberapa menit saat HP idle.
/// Tap notifikasi membuka aplikasi (payload tidak membawa data
/// pribadi; isi notifikasi generik tanpa nominal/nama akun).
class Pengingat {
  static final _plugin = FlutterLocalNotificationsPlugin();
  static bool _siap = false;
  static const _idHarian = 1001;
  static const _idAnggaran = 1002;
  static const _idTes = 1003;

  static const _detail = NotificationDetails(
    android: AndroidNotificationDetails(
      'pengingat_green_wallet',
      'Pengingat Green Wallet',
      channelDescription:
          'Pengingat catat pengeluaran dan anggaran bulanan',
      importance: Importance.high,
      priority: Priority.high,
      icon: '@mipmap/ic_launcher',
    ),
  );

  static Future<void> inisialisasi() async {
    if (_siap) return;
    try {
      tzdata.initializeTimeZones();
      // Zona lokal perangkat: pakai offset saat ini untuk memilih
      // zona IANA terdekat dari database timezone. Indonesia tidak
      // mengenal DST, jadi pemetaan offset ini stabil.
      final offset = DateTime.now().timeZoneOffset;
      tz.Location? cocok;
      for (final lokasi in tz.timeZoneDatabase.locations.values) {
        if (tz.TZDateTime.now(lokasi).timeZoneOffset == offset &&
            (lokasi.name.startsWith('Asia/') ||
                lokasi.name == 'UTC')) {
          cocok = lokasi;
          if (lokasi.name.startsWith('Asia/')) break;
        }
      }
      tz.setLocalLocation(cocok ?? tz.UTC);
      await _plugin.initialize(
        const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        ),
      );
      _siap = true;
    } catch (_) {
      _siap = false; // aplikasi tetap jalan tanpa notifikasi
    }
  }

  /// Minta izin notifikasi Android 13+. True bila diizinkan
  /// (atau Android lama yang tidak butuh izin runtime).
  static Future<bool> mintaIzin() async {
    await inisialisasi();
    if (!_siap) return false;
    try {
      final android = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      if (android == null) return false;
      final hasil = await android.requestNotificationsPermission();
      return hasil ?? true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> izinAktif() async {
    await inisialisasi();
    if (!_siap) return false;
    try {
      final android = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      return await android?.areNotificationsEnabled() ?? false;
    } catch (_) {
      return false;
    }
  }

  static tz.TZDateTime _berikutnya(int jam, int menit) {
    final kini = tz.TZDateTime.now(tz.local);
    var target =
        tz.TZDateTime(tz.local, kini.year, kini.month, kini.day, jam, menit);
    if (!target.isAfter(kini)) {
      target = target.add(const Duration(days: 1));
    }
    return target;
  }

  /// Jadwalkan ulang dari pengaturan tersimpan. Dipanggil saat
  /// aplikasi dibuka, toggle/jam berubah, anggaran berubah, dan
  /// sesudah sinkron cloud (pengaturan akun bisa berubah).
  /// [pengeluaranBulanIni] & [anggaran] dalam sen.
  static Future<void> jadwalkanUlang({
    required bool aktif,
    required int jam,
    required int menit,
    required bool pengingatAnggaran,
    required int pengeluaranBulanIni,
    required int anggaran,
  }) async {
    await inisialisasi();
    if (!_siap) return;
    try {
      await _plugin.cancel(_idHarian);
      await _plugin.cancel(_idAnggaran);
      if (!aktif) return;
      await _plugin.zonedSchedule(
        _idHarian,
        'Sudah catat pengeluaran hari ini? 💚',
        'Ketuk untuk membuka Green Wallet dan catat '
            'pengeluaranmu sebelum lupa.',
        _berikutnya(jam, menit),
        _detail,
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        uiLocalNotificationDateInterpretation:
            UILocalNotificationDateInterpretation.absoluteTime,
        matchDateTimeComponents: DateTimeComponents.time,
        payload: 'pengingat_harian',
      );
      // Anggaran: ingatkan sekali besok pagi bila sudah >=80%
      // terpakai; dijadwalkan ulang tiap aplikasi dibuka/diubah
      // sehingga berhenti sendiri bila anggaran dinaikkan.
      if (pengingatAnggaran &&
          anggaran > 0 &&
          pengeluaranBulanIni >= anggaran * 0.8) {
        final persen = (pengeluaranBulanIni / anggaran * 100).round();
        await _plugin.zonedSchedule(
          _idAnggaran,
          persen >= 100
              ? 'Anggaran bulan ini sudah terlampaui ⚠️'
              : 'Anggaran bulan ini $persen% terpakai ⚠️',
          'Ketuk untuk cek sisa anggaranmu di Green Wallet.',
          _berikutnya(8, 0),
          _detail,
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
          payload: 'pengingat_anggaran',
        );
      }
    } catch (_) {
      // Izin ditolak / OEM membatasi: jangan crash-kan aplikasi.
    }
  }

  static Future<void> batalkanSemua() async {
    await inisialisasi();
    if (!_siap) return;
    try {
      await _plugin.cancel(_idHarian);
      await _plugin.cancel(_idAnggaran);
      await _plugin.cancel(_idTes);
    } catch (_) {}
  }

  /// Notifikasi tes langsung, untuk membuktikan izin + channel
  /// bekerja di HP pengguna.
  static Future<bool> tes() async {
    if (!await mintaIzin()) return false;
    try {
      await _plugin.show(
        _idTes,
        'Pengingat Green Wallet aktif 💚',
        'Begini tampilan pengingat harianmu nanti.',
        _detail,
        payload: 'pengingat_tes',
      );
      return true;
    } catch (_) {
      return false;
    }
  }
}

class Db {
  static Database? _db;

  static Future<Database> get db async {
    if (_db != null) return _db!;
    final dir = await getApplicationDocumentsDirectory();
    _db = await openDatabase(
      '${dir.path}/green_wallet.db',
      version: 7,
      onCreate: (db, v) async {
        await db.execute('''
        CREATE TABLE transaksi(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          jenis TEXT NOT NULL,
          jumlah INTEGER NOT NULL,
          kategori TEXT NOT NULL,
          catatan TEXT NOT NULL DEFAULT '',
          tanggal TEXT NOT NULL,
          rekening TEXT NOT NULL DEFAULT 'Utama',
          cloud_id TEXT,
          diubah_pada INTEGER NOT NULL DEFAULT 0,
          terhapus INTEGER NOT NULL DEFAULT 0
        )''');
        await db.execute(
            'CREATE TABLE pengaturan(kunci TEXT PRIMARY KEY, nilai TEXT)');
        await db.execute('''CREATE TABLE notif_diproses(
          id TEXT PRIMARY KEY, waktu INTEGER NOT NULL)''');
        await db.execute('''CREATE TABLE pocket(
          id INTEGER PRIMARY KEY AUTOINCREMENT, jenis TEXT NOT NULL,
          nama TEXT NOT NULL, ikon TEXT NOT NULL, warna INTEGER NOT NULL,
          cloud_id TEXT, diubah_pada INTEGER NOT NULL DEFAULT 0,
          terhapus INTEGER NOT NULL DEFAULT 0)''');
      },
      onUpgrade: (db, lama, baru) async {
        await db.execute(
            'CREATE TABLE IF NOT EXISTS pengaturan(kunci TEXT PRIMARY KEY, nilai TEXT)');
        await db.execute('''CREATE TABLE IF NOT EXISTS notif_diproses(
          id TEXT PRIMARY KEY, waktu INTEGER NOT NULL)''');
        await db.execute('''CREATE TABLE IF NOT EXISTS pocket(
          id INTEGER PRIMARY KEY AUTOINCREMENT, jenis TEXT NOT NULL,
          nama TEXT NOT NULL, ikon TEXT NOT NULL, warna INTEGER NOT NULL,
          cloud_id TEXT, diubah_pada INTEGER NOT NULL DEFAULT 0,
          terhapus INTEGER NOT NULL DEFAULT 0)''');
        if (lama < 5) {
          // Nominal lama rupiah bulat -> sen (x100), nilai tidak berubah.
          await db.execute(
              'UPDATE transaksi SET jumlah = jumlah * 100');
          final rows = await db.query('pengaturan',
              where: 'kunci = ?', whereArgs: ['anggaran'], limit: 1);
          if (rows.isNotEmpty) {
            final lamaAnggaran =
                int.tryParse('${rows.first['nilai'] ?? ''}') ?? 0;
            if (lamaAnggaran > 0) {
              await db.update(
                  'pengaturan', {'nilai': '${lamaAnggaran * 100}'},
                  where: 'kunci = ?', whereArgs: ['anggaran']);
            }
          }
        }
        if (lama < 7) {
          // Multi rekening: transaksi lama masuk rekening Utama.
          try {
            await db.execute(
                "ALTER TABLE transaksi ADD COLUMN rekening "
                "TEXT NOT NULL DEFAULT 'Utama'");
          } catch (_) {
            // Kolom sudah ada (instalasi sebagian), abaikan.
          }
        }
        if (lama < 3) {
          await db.execute(
              'ALTER TABLE transaksi ADD COLUMN cloud_id TEXT');
          await db.execute(
              'ALTER TABLE transaksi ADD COLUMN diubah_pada INTEGER NOT NULL DEFAULT 0');
          await db.execute(
              'ALTER TABLE transaksi ADD COLUMN terhapus INTEGER NOT NULL DEFAULT 0');
        }
      },
    );
    return _db!;
  }

  static Future<List<Transaksi>> sebulan(DateTime bulan) async {
    final d = await db;
    final awal = DateTime(bulan.year, bulan.month, 1);
    final akhir = DateTime(bulan.year, bulan.month + 1, 1);
    final rows = await d.query(
      'transaksi',
      where: 'terhapus = 0 AND tanggal >= ? AND tanggal < ?',
      whereArgs: [
        awal.toIso8601String().substring(0, 10),
        akhir.toIso8601String().substring(0, 10),
      ],
      orderBy: 'tanggal DESC, id DESC',
    );
    return rows.map(Transaksi.fromMap).toList();
  }

  static Future<void> simpan(Transaksi t) async {
    t.diubahPada = DateTime.now().millisecondsSinceEpoch;
    final d = await db;
    if (t.id == null) {
      t.id = await d.insert('transaksi', t.toMap());
    } else {
      await d.update('transaksi', t.toMap(),
          where: 'id = ?', whereArgs: [t.id]);
    }
    unawaited(Cloud.sinkronkan());
  }

  static Future<void> hapus(int id) async {
    final d = await db;
    await d.update(
        'transaksi',
        {
          'terhapus': 1,
          'diubah_pada': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [id]);
    unawaited(Cloud.sinkronkan());
  }

  /// Semua baris termasuk yang terhapus (buat sinkron cloud).
  static Future<List<Transaksi>> semuaMentah() async {
    final d = await db;
    final rows = await d.query('transaksi');
    return rows.map(Transaksi.fromMap).toList();
  }

  static Future<void> timpaDariCloud(Transaksi t) async {
    final d = await db;
    if (t.id == null) {
      t.id = await d.insert('transaksi', t.toMap());
    } else {
      await d.update('transaksi', t.toMap(),
          where: 'id = ?', whereArgs: [t.id]);
    }
  }

  static Future<List<Pocket>> pockets(String jenis) async {
    final d = await db;
    final rows = await d.query('pocket',
        where: 'terhapus = 0 AND jenis = ?', whereArgs: [jenis],
        orderBy: 'nama COLLATE NOCASE');
    return rows.map(Pocket.fromMap).toList();
  }

  static Future<void> muatPocketCache() async {
    final d = await db;
    final rows = await d.query('pocket', where: 'terhapus = 0');
    pocketCache = rows.map(Pocket.fromMap).toList();
  }

  static Future<void> simpanPocket(Pocket p) async {
    p.diubahPada = DateTime.now().millisecondsSinceEpoch;
    p.terhapus = false;
    final d = await db;
    if (p.id == null) {
      p.id = await d.insert('pocket', p.toMap());
    } else {
      await d.update('pocket', p.toMap(), where: 'id = ?', whereArgs: [p.id]);
    }
    await muatPocketCache();
    unawaited(Cloud.sinkronkan());
  }

  static Future<void> gantiNamaPocket(
      String jenis, String lama, String baru) async {
    if (lama == baru) return;
    final d = await db;
    await d.update(
        'transaksi',
        {
          'kategori': baru,
          'diubah_pada': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'jenis = ? AND kategori = ?',
        whereArgs: [jenis, lama]);
  }

  static Future<void> hapusPocket(Pocket p) async {
    final d = await db;
    await d.update('pocket',
        {'terhapus': 1, 'diubah_pada': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?', whereArgs: [p.id]);
    await muatPocketCache();
    unawaited(Cloud.sinkronkan());
  }

  static Future<List<Pocket>> semuaPocketMentah() async {
    final d = await db;
    return (await d.query('pocket')).map(Pocket.fromMap).toList();
  }

  static Future<void> timpaPocketDariCloud(Pocket p) async {
    final d = await db;
    if (p.id == null) {
      p.id = await d.insert('pocket', p.toMap());
    } else {
      await d.update('pocket', p.toMap(), where: 'id = ?', whereArgs: [p.id]);
    }
  }

  static Future<void> kosongkan() async {
    final d = await db;
    await d.delete('transaksi');
    await d.delete('pocket');
    await d.delete('notif_diproses');
    await BacaNotif.kosongkan();
    pocketCache = [];
    await d.delete('pengaturan',
        where: 'kunci IN (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        whereArgs: [
          'anggaran',
          'notifikasi',
          'notif_jam',
          'notif_anggaran',
          'nominal_tersembunyi',
          'mode_gelap',
          'pengaturan_cap',
          'pemilik_uid',
          'foto_profil_base64',
          'foto_profil_cap',
          'foto_profil_terhapus',
          'baca_notif',
          'fitur_target_json',
          'fitur_rekening_json',
          'fitur_hutang_json',
          'pin_aktif',
          'pin_hash',
          'pin_garam',
          'biometrik_aktif'
        ]);
    // Akun berikutnya/tamu mulai dari bawaan: nominal tersembunyi.
    nominalTersembunyi.value = true;
  }

  /// Hash notifikasi yang sudah dikonfirmasi/diabaikan, supaya
  /// notifikasi yang sama tidak muncul lagi. Hanya lokal.
  static Future<Set<String>> notifDiproses() async {
    final d = await db;
    final batas = DateTime.now()
        .subtract(const Duration(days: 30))
        .millisecondsSinceEpoch;
    await d.delete('notif_diproses',
        where: 'waktu < ?', whereArgs: [batas]);
    final rows = await d.query('notif_diproses', columns: ['id']);
    return rows.map((r) => '${r['id']}').toSet();
  }

  static Future<void> tandaiNotifDiproses(String id) async {
    final d = await db;
    await d.insert(
        'notif_diproses',
        {'id': id, 'waktu': DateTime.now().millisecondsSinceEpoch},
        conflictAlgorithm: ConflictAlgorithm.replace);
    await BacaNotif.hapus(id);
  }

  static Future<List<Transaksi>> semua() async {
    final d = await db;
    final rows = await d.query('transaksi',
        where: 'terhapus = 0', orderBy: 'tanggal DESC, id DESC');
    return rows.map(Transaksi.fromMap).toList();
  }

  static Future<String?> ambilPengaturan(String kunci) async {
    final d = await db;
    final rows = await d.query('pengaturan',
        where: 'kunci = ?', whereArgs: [kunci], limit: 1);
    if (rows.isEmpty) return null;
    return rows.first['nilai'] as String?;
  }

  /// Foto profil disimpan sebagai JPEG/PNG kecil base64 di tabel
  /// pengaturan. Guest bisa memakai; saat login pertama foto lokal
  /// diklaim akun itu, lalu disinkron ke profil cloud miliknya.
  static Future<({String base64, int cap, bool terhapus})>
      ambilFotoProfil() async {
    return (
      base64: await ambilPengaturan('foto_profil_base64') ?? '',
      cap: int.tryParse(await ambilPengaturan('foto_profil_cap') ?? '') ?? 0,
      terhapus: await ambilPengaturan('foto_profil_terhapus') == '1',
    );
  }

  static Future<void> simpanFotoProfil({
    required String base64,
    required int cap,
    required bool terhapus,
    bool keCloud = true,
  }) async {
    await simpanPengaturan('foto_profil_base64', terhapus ? '' : base64,
        keCloud: false);
    await simpanPengaturan('foto_profil_cap', '$cap', keCloud: false);
    await simpanPengaturan(
        'foto_profil_terhapus', terhapus ? '1' : '0',
        keCloud: false);
    if (keCloud) unawaited(Cloud.sinkronkan());
  }

  static Future<void> simpanPengaturan(String kunci, String nilai,
      {bool keCloud = true}) async {
    final d = await db;
    await d.insert('pengaturan', {'kunci': kunci, 'nilai': nilai},
        conflictAlgorithm: ConflictAlgorithm.replace);
    if (keCloud &&
        const {
            'anggaran',
            'notifikasi',
            'notif_jam',
            'notif_anggaran',
            'nominal_tersembunyi',
            'mode_gelap',
            'fitur_target_json',
            'fitur_rekening_json',
            'fitur_hutang_json'
          }.contains(kunci)) {
      await d.insert(
          'pengaturan',
          {
            'kunci': 'pengaturan_cap',
            'nilai': '${DateTime.now().millisecondsSinceEpoch}'
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
      unawaited(Cloud.sinkronkan());
    }
  }
}


// ---------------------------------------------------------------- cloud
/// Login Google + sinkron Firestore per akun.
/// Jalur data: users/{uid}/transaksi/{cloudId} dan
/// users/{uid}/pengaturan/utama. Aturan Firestore wajib
/// membatasi tiap pengguna hanya ke users/{uid} miliknya.
class Cloud {
  static bool siap = true; // false bila Firebase belum terpasang
  static bool _jalan = false;
  static bool _ulang = false;
  static String status = 'Belum masuk';
  static Future<void>? _googleSiap;

  static User? get pengguna =>
      siap ? FirebaseAuth.instance.currentUser : null;

  /// google_sign_in 7.x: singleton + initialize() tepat sekali
  /// sebelum authenticate()/signOut(). serverClientId diambil
  /// otomatis dari oauth_client client_type 3 di
  /// google-services.json oleh plugin google-services.
  static Future<void> _siapkanGoogle() {
    return _googleSiap ??= GoogleSignIn.instance.initialize().catchError(
      (Object e) {
        _googleSiap = null; // izinkan coba lagi bila gagal sesaat
        throw e;
      },
    );
  }

  static Future<User?> masukGoogle() async {
    if (!siap) {
      throw StateError(
          'Firebase belum terpasang (google-services.json belum ada).');
    }
    await _siapkanGoogle();
    final GoogleSignInAccount akun;
    try {
      akun = await GoogleSignIn.instance.authenticate();
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled) {
        return null; // pengguna membatalkan
      }
      rethrow;
    }
    final idToken = akun.authentication.idToken;
    if (idToken == null) {
      throw StateError(
          'Masuk Google tidak memberi token identitas. Cek SHA-1 dan '
          'google-services.json terbaru di Firebase.');
    }
    final kredensial = GoogleAuthProvider.credential(idToken: idToken);
    final hasil =
        await FirebaseAuth.instance.signInWithCredential(kredensial);
    await _siapkanAkun(hasil.user!);
    return hasil.user;
  }

  static Future<void> keluar() async {
    if (!siap) return;
    await sinkronkan(); // dorong perubahan terakhir sebelum keluar
    await _siapkanGoogle();
    await GoogleSignIn.instance.signOut();
    await FirebaseAuth.instance.signOut();
    await Pengingat.batalkanSemua();
    // Data akun tidak boleh terlihat mode tamu/pengguna berikutnya
    // di HP yang sama. Salinan cloud tetap utuh.
    await Db.kosongkan();
    status = 'Belum masuk';
  }

  /// Data lokal lama (sebelum ada login) diklaim akun pertama
  /// yang login. Bila HP dipakai akun lain, data lokal akun
  /// sebelumnya dikosongkan dulu supaya tidak bocor/tercampur,
  /// lalu data akun baru ditarik dari cloud.
  static Future<void> _siapkanAkun(User u) async {
    final pemilik = await Db.ambilPengaturan('pemilik_uid');
    if (pemilik != null && pemilik != u.uid) {
      await Pengingat.batalkanSemua();
      await Db.kosongkan();
    }
    await Db.simpanPengaturan('pemilik_uid', u.uid, keCloud: false);
    await sinkronkan();
  }

  static Future<void> sinkronkan() async {
    final u = pengguna;
    if (!siap || u == null) return;
    if (_jalan) {
      _ulang = true; // perubahan saat sinkron tidak hilang
      return;
    }
    _jalan = true;
    try {
      final fs = FirebaseFirestore.instance;
      final koleksi =
          fs.collection('users').doc(u.uid).collection('transaksi');
      final lokal = await Db.semuaMentah();
      final perCloudId = {
        for (final t in lokal)
          if (t.cloudId != null) t.cloudId!: t
      };

      // 1) Tarik dari cloud, yang lebih baru menang.
      final snap = await koleksi.get();
      for (final dok in snap.docs) {
        final jauh = Transaksi.fromCloudAman(dok.id, dok.data());
        if (jauh == null) continue;
        final dekat = perCloudId[dok.id];
        if (dekat == null) {
          await Db.timpaDariCloud(jauh);
          perCloudId[dok.id] = jauh;
        } else if (jauh.diubahPada > dekat.diubahPada) {
          jauh.id = dekat.id;
          await Db.timpaDariCloud(jauh);
          perCloudId[dok.id] = jauh;
        }
      }

      // 2) Dorong lokal yang belum ada / lebih baru, batch
      // dipecah 400 (batas Firestore 500 operasi per batch).
      final snapUlang = {for (final d in snap.docs) d.id: d.data()};
      final dorong = <Transaksi>[];
      for (final t in await Db.semuaMentah()) {
        if (t.cloudId == null) {
          t.cloudId = koleksi.doc().id;
          if (t.diubahPada == 0) {
            t.diubahPada = DateTime.now().millisecondsSinceEpoch;
          }
          await Db.timpaDariCloud(t);
          dorong.add(t);
        } else {
          final jauh = snapUlang[t.cloudId];
          if (jauh != null &&
              t.diubahPada >
                  ((jauh['diubah_pada'] as num?)?.toInt() ?? 0)) {
            dorong.add(t);
          }
        }
      }
      for (var i = 0; i < dorong.length; i += 400) {
        final batch = fs.batch();
        for (final t in dorong.skip(i).take(400)) {
          batch.set(koleksi.doc(t.cloudId), t.toCloud());
        }
        await batch.commit();
      }

      // 3) Pocket kustom.
      final koleksiPocket =
          fs.collection('users').doc(u.uid).collection('pocket');
      final snapPocket = await koleksiPocket.get();
      final lokalPocket = await Db.semuaPocketMentah();
      final perPocketId = {
        for (final p in lokalPocket)
          if (p.cloudId != null) p.cloudId!: p
      };
      for (final dok in snapPocket.docs) {
        final jauh = Pocket.fromCloudAman(dok.id, dok.data());
        if (jauh == null) continue;
        final dekat = perPocketId[dok.id];
        if (dekat == null) {
          await Db.timpaPocketDariCloud(jauh);
          perPocketId[dok.id] = jauh;
        } else if (jauh.diubahPada > dekat.diubahPada) {
          jauh.id = dekat.id;
          await Db.timpaPocketDariCloud(jauh);
          perPocketId[dok.id] = jauh;
        }
      }
      final jauhPocket = {for (final d in snapPocket.docs) d.id: d.data()};
      final dorongPocket = <Pocket>[];
      for (final p in await Db.semuaPocketMentah()) {
        if (p.cloudId == null) {
          p.cloudId = koleksiPocket.doc().id;
          if (p.diubahPada == 0) {
            p.diubahPada = DateTime.now().millisecondsSinceEpoch;
          }
          await Db.timpaPocketDariCloud(p);
          dorongPocket.add(p);
        } else if (jauhPocket[p.cloudId] != null &&
            p.diubahPada >
                ((jauhPocket[p.cloudId]!['diubah_pada'] as num?)
                        ?.toInt() ??
                    0)) {
          dorongPocket.add(p);
        }
      }
      for (var i = 0; i < dorongPocket.length; i += 400) {
        final batch = fs.batch();
        for (final p in dorongPocket.skip(i).take(400)) {
          batch.set(koleksiPocket.doc(p.cloudId), p.toCloud());
        }
        await batch.commit();
      }
      await Db.muatPocketCache();

      // 4) Pengaturan (anggaran/notifikasi/mode gelap).
      final refSet = fs
          .collection('users')
          .doc(u.uid)
          .collection('pengaturan')
          .doc('utama');
      final setSnap = await refSet.get();
      final capLokal =
          int.tryParse(await Db.ambilPengaturan('pengaturan_cap') ??
                  '') ??
              0;
      final capJauh =
          (setSnap.data()?['diubah_pada'] as num?)?.toInt() ?? 0;
      if (setSnap.exists && capJauh > capLokal) {
        final m = setSnap.data()!;
        for (final k in FiturData.semuaKunci) {
          if (m[k] is String) {
            await FiturData.gabungDariCloud(k, m[k] as String);
          }
        }
        for (final k in [
          'anggaran',
          'notifikasi',
          'notif_jam',
          'notif_anggaran',
          'nominal_tersembunyi',
          'mode_gelap'
        ]) {
          if (m[k] != null) {
            // Cloud lama: anggaran rupiah bulat. Cloud baru membawa
            // anggaran_sen yang persis termasuk desimal.
            final nilai = k == 'anggaran'
                ? '${m['anggaran_sen'] ?? ((int.tryParse('${m[k]}') ?? 0) * 100)}'
                : '${m[k]}';
            await Db.simpanPengaturan(k, nilai, keCloud: false);
          }
        }
        await Db.simpanPengaturan('pengaturan_cap', '$capJauh',
            keCloud: false);
        nominalTersembunyi.value =
            await Db.ambilPengaturan('nominal_tersembunyi') != '0';
      } else if (capLokal > capJauh) {
        final anggaranSen =
            int.tryParse(await Db.ambilPengaturan('anggaran') ?? '') ?? 0;
        await refSet.set({
          'anggaran': '${(anggaranSen + 50) ~/ 100}',
          'anggaran_sen': '$anggaranSen',
          'notifikasi':
              await Db.ambilPengaturan('notifikasi') ?? '1',
          'notif_jam':
              await Db.ambilPengaturan('notif_jam') ?? '20:00',
          'notif_anggaran':
              await Db.ambilPengaturan('notif_anggaran') ?? '1',
          'nominal_tersembunyi':
              await Db.ambilPengaturan('nominal_tersembunyi') ?? '1',
          'mode_gelap':
              await Db.ambilPengaturan('mode_gelap') ?? '0',
          'fitur_target_json':
              await Db.ambilPengaturan('fitur_target_json') ?? '[]',
          'fitur_rekening_json':
              await Db.ambilPengaturan('fitur_rekening_json') ?? '[]',
          'fitur_hutang_json':
              await Db.ambilPengaturan('fitur_hutang_json') ?? '[]',
          'diubah_pada': capLokal,
        });
      }
      // 5) Foto profil di dokumen terpisah supaya tidak tertimpa
      // sinkron pengaturan. Yang cap-nya lebih baru menang;
      // hapus memakai tombstone agar tidak hidup lagi dari cloud.
      final refProfil = fs
          .collection('users')
          .doc(u.uid)
          .collection('profil')
          .doc('utama');
      final profilSnap = await refProfil.get();
      final lokalProfil = await Db.ambilFotoProfil();
      final dataProfil = profilSnap.data();
      final capProfilJauh =
          (dataProfil?['diubah_pada'] as num?)?.toInt() ?? 0;
      if (profilSnap.exists && capProfilJauh > lokalProfil.cap) {
        final fotoJauh = dataProfil?['foto_base64'];
        final terhapusJauh = dataProfil?['terhapus'] == true;
        await Db.simpanFotoProfil(
          base64: !terhapusJauh && fotoJauh is String ? fotoJauh : '',
          cap: capProfilJauh,
          terhapus: terhapusJauh,
          keCloud: false,
        );
      } else if (lokalProfil.cap > capProfilJauh) {
        await refProfil.set({
          'foto_base64': lokalProfil.terhapus ? '' : lokalProfil.base64,
          'diubah_pada': lokalProfil.cap,
          'terhapus': lokalProfil.terhapus,
        });
      }
      status = 'Tersinkron ${labelTanggal(DateTime.now())}';
    } catch (e) {
      status = 'Sinkron gagal, data lokal aman. Coba lagi nanti.';
    } finally {
      _jalan = false;
      if (_ulang) {
        _ulang = false;
        unawaited(sinkronkan());
      }
    }
  }
}

// ---------------------------------------------------------------- parser struk
/// Ambil TOTAL paling bawah struk (sesudah subtotal/diskon), bukan
/// subtotal, harga item, nomor rekening, atau tulisan pinggir kertas.
/// Hasil hanya usulan — pengguna konfirmasi di formulir sebelum simpan.
class HasilScan {
  int total = 0; // sen, sama seperti Transaksi.jumlah
  int skor = 0;
  String metode = '';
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
    'totalakhir', 'nominaltransaksi', 'nilaitransaksi',
    'nominalpembayaran', 'jumlahyangdibayar', 'bayarsebesar',
    'dibayarsebesar', 'pembayaransebesar', 'totalqris',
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
      .replaceAll('nomina1', 'nominal')
      .replaceAll('tota|', 'total')
      .replaceAll('bayar:', 'bayar');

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
    if ((low.contains('pembayaran') || low.contains('dibayar') ||
            low.contains('bayar')) &&
        !low.contains('tunai') &&
        !low.contains('kembali') &&
        !low.contains('kembalian')) {
      return 88;
    }
    if (low.contains('qris') || low.contains('debit') ||
        low.contains('e-wallet') || low.contains('ewallet')) {
      return 82;
    }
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
      final sesudah = s.substring(
          m.end, m.end + 6 > s.length ? s.length : m.end + 6);
      final adaRp = m.group(1) != null ||
          RegExp(r'^\s*(rp\.?|idr)\b', caseSensitive: false)
              .hasMatch(sesudah);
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

  static (int, int) _tebakTotal(List<String> baris) {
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
    if (terbaik > 0) {
      // Validasi aritmetika: subtotal - diskon = total final.
      final semua = <int>[];
      for (final b in baris) {
        semua.addAll(_angkaDiBaris(b, true).map((a) => a.$1));
      }
      for (final a in semua) {
        for (final d in semua) {
          if (a - d == terbaik && a > terbaik) {
            return (terbaik, skorTerbaik + 12);
          }
        }
      }
      return (terbaik, skorTerbaik);
    }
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
    return terbesar >= 1000 ? (terbesar, 35) : (0, 0);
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
    final tebakan = _tebakTotal(baris);
    h.total = tebakan.$1 * 100; // parser OCR: rupiah -> sen
    h.skor = tebakan.$2;
    h.metode = h.total > 0 ? 'OCR struk' : '';
    h.tanggal = _tebakTanggal(teks);
    h.kategori = _tebakKategori(teks.toLowerCase());
    return h;
  }
}

// ---------------------------------------------------------------- aplikasi
// Tampilan sesuai konsep Green Wallet: splash hijau, beranda, riwayat,
// diagram, pengaturan, tambah transaksi + scan struk. Animasi halus di
// splash, transisi halaman/tab, angka hitung naik, dan grafik.
const _oranye = Color(0xFFF39A18);
const _gradienHijau = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [Color(0xFF5CF08A), Color(0xFF22C55E), Color(0xFF0E7A3E)],
);

/// Ikon kategori gaya referensi: glyph solid warna-warni yang
/// langsung terbaca di dalam lingkaran pastel (lihat
/// [LingkaranIkonPastel]). Nama kategori tidak berubah agar data
/// lama tetap cocok.
const _ikonKategori = <String, IconData>{
  'Makanan & Minuman': Icons.restaurant_menu,
  'Makan & Minum': Icons.restaurant_menu,
  'Transportasi': Icons.directions_bus_filled,
  'beli bensin': Icons.local_gas_station,
  'bayar parkir': Icons.local_parking,
  'Belanja': Icons.shopping_bag,
  'Tagihan': Icons.receipt_long,
  'Kesehatan': Icons.health_and_safety,
  'Hiburan': Icons.movie_filter,
  'Pendidikan': Icons.menu_book,
  'Gaji': Icons.payments,
  'Bonus': Icons.card_giftcard,
  'Jualan': Icons.storefront,
  'Transfer Masuk': Icons.swap_horiz,
  'Transfer': Icons.swap_horiz,
  'Lainnya': Icons.help_center,
};

/// Pasangan warna kategori: ikon pekat di atas latar pastel.
/// Enam kategori pertama persis Rangkuman Desain; sisanya palet
/// terkurasi dengan pola pasangan yang sama. Warna kategori tidak
/// berubah antara Light Mode dan Dark Mode.
class PasanganWarna {
  const PasanganWarna(this.ikon, this.latar);
  final Color ikon;
  final Color latar;
}

const _pasanganKategori = <String, PasanganWarna>{
  'Makanan & Minuman':
      PasanganWarna(Color(0xFFF39A18), Color(0xFFFCE9C8)),
  'Makan & Minum': PasanganWarna(Color(0xFFF39A18), Color(0xFFFCE9C8)),
  'Transportasi': PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  'beli bensin': PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  'bayar parkir': PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  'Belanja': PasanganWarna(Color(0xFFE66F86), Color(0xFFF8E2E7)),
  'Tagihan': PasanganWarna(Color(0xFFE9B91E), Color(0xFFFBF3D0)),
  'Kesehatan': PasanganWarna(Color(0xFF25B985), Color(0xFFDDF4E9)),
  'Hiburan': PasanganWarna(Color(0xFF9671D7), Color(0xFFECE5F7)),
  'Pendidikan': PasanganWarna(Color(0xFF5B8DEF), Color(0xFFE1EAFC)),
  'Gaji': PasanganWarna(Color(0xFF16B65B), Color(0xFFDDF4E9)),
  'Bonus': PasanganWarna(Color(0xFFE9B91E), Color(0xFFFBF3D0)),
  'Jualan': PasanganWarna(Color(0xFF25B985), Color(0xFFDDF4E9)),
  'Transfer Masuk': PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  'Transfer': PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  'Lainnya': PasanganWarna(Color(0xFF7FA08E), Color(0xFFE6ECE8)),
};

/// Pilihan ikon pocket ala referensi kategori: sembako, makan di
/// luar, minuman, transport, pribadi, hewan, gym, belanja,
/// pendidikan, mobil, rumah, hadiah, kerja, hobi, kecantikan,
/// perjalanan, lalu ikon khusus yang sudah ada sebelumnya.
/// Kunci lama TIDAK dihapus supaya pocket tersimpan tetap tampil.
const pilihanIkonPocket = <String, IconData>{
  'sembako': Icons.bakery_dining,
  'makanan': Icons.restaurant,
  'minuman': Icons.local_bar,
  'transportasi': Icons.directions_bus_filled,
  'pribadi': Icons.person,
  'hewan': Icons.pets,
  'olahraga': Icons.fitness_center,
  'belanja': Icons.shopping_bag,
  'pendidikan': Icons.menu_book,
  'mobil': Icons.directions_car_filled,
  'rumah': Icons.home,
  'hadiah': Icons.card_giftcard,
  'kerja': Icons.work,
  'hobi': Icons.sports_soccer,
  'kecantikan': Icons.local_florist,
  'perjalanan': Icons.flight,
  'skincare': Icons.face_retouching_natural,
  'makeup': Icons.brush,
  'parfum': Icons.spa,
  'rambut': Icons.content_cut,
  'fashion': Icons.checkroom,
  'sepatu': Icons.directions_run,
  'tas': Icons.shopping_bag,
  'aksesoris': Icons.watch,
  'elektronik': Icons.smartphone,
  'game': Icons.sports_esports,
  'buku': Icons.menu_book,
  'kopi': Icons.coffee,
  'bensin': Icons.local_gas_station,
  'tagihan': Icons.receipt_long,
  'kesehatan': Icons.health_and_safety,
  'hiburan': Icons.movie_filter,
  'anak': Icons.child_care,
  'tabungan': Icons.savings,
  'gaji': Icons.payments,
  'jualan': Icons.storefront,
  'lainnya': Icons.help_center,
};

/// Warna bawaan tiap ikon pocket: tiap ikon punya lingkaran pastel
/// dan glyph pekatnya sendiri seperti referensi, bukan satu warna
/// untuk semua ikon. Pengguna tetap bisa mengganti warna manual.
const pasanganIkonPocket = <String, PasanganWarna>{
  'sembako': PasanganWarna(Color(0xFFB07D4F), Color(0xFFF3E7DA)),
  'makanan': PasanganWarna(Color(0xFFF39A18), Color(0xFFFCE9C8)),
  'minuman': PasanganWarna(Color(0xFFF2B705), Color(0xFFFFF3C4)),
  'transportasi': PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  'pribadi': PasanganWarna(Color(0xFFE05252), Color(0xFFFBE3E3)),
  'hewan': PasanganWarna(Color(0xFFE66F86), Color(0xFFF8E2E7)),
  'olahraga': PasanganWarna(Color(0xFF14B8A6), Color(0xFFD7F5F0)),
  'belanja': PasanganWarna(Color(0xFF64748B), Color(0xFFE8EDF2)),
  'pendidikan': PasanganWarna(Color(0xFF65A30D), Color(0xFFECFCCB)),
  'mobil': PasanganWarna(Color(0xFFE05252), Color(0xFFFBE3E3)),
  'rumah': PasanganWarna(Color(0xFFC2703D), Color(0xFFFBEEDD)),
  'hadiah': PasanganWarna(Color(0xFF25B985), Color(0xFFDDF4E9)),
  'kerja': PasanganWarna(Color(0xFF475569), Color(0xFFE8EDF2)),
  'hobi': PasanganWarna(Color(0xFF0EA5A4), Color(0xFFD7F5F0)),
  'kecantikan': PasanganWarna(Color(0xFF9671D7), Color(0xFFECE5F7)),
  'perjalanan': PasanganWarna(Color(0xFFE05252), Color(0xFFFBE3E3)),
  'skincare': PasanganWarna(Color(0xFFE66F86), Color(0xFFF8E2E7)),
  'makeup': PasanganWarna(Color(0xFFD946EF), Color(0xFFFAE8FF)),
  'parfum': PasanganWarna(Color(0xFF9671D7), Color(0xFFECE5F7)),
  'rambut': PasanganWarna(Color(0xFFB07D4F), Color(0xFFF3E7DA)),
  'fashion': PasanganWarna(Color(0xFFEC4899), Color(0xFFFCE7F3)),
  'sepatu': PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  'tas': PasanganWarna(Color(0xFFC2703D), Color(0xFFFBEEDD)),
  'aksesoris': PasanganWarna(Color(0xFFE9B91E), Color(0xFFFBF3D0)),
  'elektronik': PasanganWarna(Color(0xFF5B8DEF), Color(0xFFE1EAFC)),
  'game': PasanganWarna(Color(0xFF7C6BD9), Color(0xFFECE5F7)),
  'buku': PasanganWarna(Color(0xFF65A30D), Color(0xFFECFCCB)),
  'kopi': PasanganWarna(Color(0xFFB07D4F), Color(0xFFF3E7DA)),
  'bensin': PasanganWarna(Color(0xFFF97316), Color(0xFFFFEDD5)),
  'tagihan': PasanganWarna(Color(0xFFE9B91E), Color(0xFFFBF3D0)),
  'kesehatan': PasanganWarna(Color(0xFF25B985), Color(0xFFDDF4E9)),
  'hiburan': PasanganWarna(Color(0xFF9671D7), Color(0xFFECE5F7)),
  'anak': PasanganWarna(Color(0xFFF59E0B), Color(0xFFFEF3C7)),
  'tabungan': PasanganWarna(Color(0xFF16B65B), Color(0xFFDDF4E9)),
  'gaji': PasanganWarna(Color(0xFF16B65B), Color(0xFFDDF4E9)),
  'jualan': PasanganWarna(Color(0xFF0EA5A4), Color(0xFFD7F5F0)),
  'lainnya': PasanganWarna(Color(0xFF64748B), Color(0xFFE8EDF2)),
};

/// Label tampil ikon pocket, semuanya bahasa Indonesia.
/// Kunci internal (mis. 'skincare') tidak diubah supaya pocket
/// yang sudah tersimpan tetap cocok; yang berubah hanya tulisan
/// yang dilihat pengguna, bukan nama datanya.
const labelIkonPocket = <String, String>{
  'sembako': 'Sembako',
  'makanan': 'Makanan',
  'minuman': 'Minuman',
  'transportasi': 'Transportasi',
  'pribadi': 'Pribadi',
  'hewan': 'Hewan',
  'olahraga': 'Olahraga',
  'belanja': 'Belanja',
  'pendidikan': 'Pendidikan',
  'mobil': 'Mobil',
  'rumah': 'Rumah',
  'hadiah': 'Hadiah',
  'kerja': 'Kerja',
  'hobi': 'Hobi',
  'kecantikan': 'Kecantikan',
  'perjalanan': 'Perjalanan',
  'skincare': 'Perawatan Kulit',
  'makeup': 'Riasan',
  'parfum': 'Parfum',
  'rambut': 'Rambut',
  'fashion': 'Busana',
  'sepatu': 'Sepatu',
  'tas': 'Tas',
  'aksesoris': 'Aksesori',
  'elektronik': 'Elektronik',
  'game': 'Permainan',
  'buku': 'Buku',
  'kopi': 'Kopi',
  'bensin': 'Bensin',
  'tagihan': 'Tagihan',
  'kesehatan': 'Kesehatan',
  'hiburan': 'Hiburan',
  'anak': 'Anak',
  'tabungan': 'Tabungan',
  'gaji': 'Gaji',
  'jualan': 'Jualan',
  'lainnya': 'Lainnya',
};

String labelIkon(String kunci) => labelIkonPocket[kunci] ?? 'Lainnya';

PasanganWarna pasanganBawaanIkonPocket(String ikon) =>
    pasanganIkonPocket[ikon] ??
    const PasanganWarna(Color(0xFF7FA08E), Color(0xFFE6ECE8));

/// Saran ikon otomatis dari nama pocket; pengguna tetap bisa
/// menggantinya manual sebelum menyimpan.
String saranIkonPocket(String nama) {
  final n = nama.toLowerCase();
  bool ada(List<String> kata) => kata.any(n.contains);
  if (ada(['skincare', 'skin care', 'wajah', 'serum', 'sunscreen',
      'moisturizer', 'facial', 'jerawat', 'glowing'])) return 'skincare';
  if (ada(['makeup', 'make up', 'lipstik', 'bedak', 'foundation',
      'kosmetik'])) return 'makeup';
  if (ada(['kecantikan', 'beauty', 'salon kecantikan'])) {
    return 'kecantikan';
  }
  if (ada(['parfum', 'perfume', 'wangi', 'body mist'])) return 'parfum';
  if (ada(['rambut', 'salon', 'barber', 'hair'])) return 'rambut';
  if (ada(['sepatu', 'sneaker', 'sandal'])) return 'sepatu';
  if (ada(['tas', 'dompet', 'backpack', 'ransel'])) return 'tas';
  if (ada(['jam', 'aksesoris', 'kacamata', 'perhiasan', 'cincin'])) {
    return 'aksesoris';
  }
  if (ada(['baju', 'pakaian', 'fashion', 'outfit', 'celana', 'hijab'])) {
    return 'fashion';
  }
  if (ada(['hp', 'handphone', 'elektronik', 'gadget', 'laptop',
      'komputer', 'charger'])) return 'elektronik';
  if (ada(['game', 'gaming', 'top up', 'diamond'])) return 'game';
  if (ada(['buku', 'novel', 'komik'])) return 'buku';
  if (ada(['sembako', 'groceries', 'grocery', 'dapur', 'beras'])) {
    return 'sembako';
  }
  if (ada(['minuman', 'drink', 'jus', 'soda', 'boba', 'teh'])) {
    return 'minuman';
  }
  if (ada(['kopi', 'coffee', 'cafe', 'kafe'])) return 'kopi';
  if (ada(['makan', 'jajan', 'kuliner', 'resto', 'snack'])) return 'makanan';
  if (ada(['bensin', 'bbm', 'pertamax', 'pertalite'])) return 'bensin';
  if (ada(['mobil', 'car'])) return 'mobil';
  if (ada(['motor', 'transport', 'ojek', 'parkir', 'tol', 'kereta',
      'bus', 'ojol'])) {
    return 'transportasi';
  }
  if (ada(['pribadi', 'personal', 'diri'])) return 'pribadi';
  if (ada(['hobi', 'bola', 'futsal', 'musik', 'seni', 'fotografi'])) {
    return 'hobi';
  }
  if (ada(['perjalanan', 'liburan', 'travel', 'wisata', 'hotel',
      'pesawat', 'tiket'])) {
    return 'perjalanan';
  }
  if (ada(['rumah', 'kos', 'kontrakan', 'sewa'])) return 'rumah';
  if (ada(['listrik', 'air', 'internet', 'wifi', 'pulsa', 'tagihan',
      'pln', 'bpjs'])) return 'tagihan';
  if (ada(['obat', 'dokter', 'kesehatan', 'vitamin', 'rumah sakit'])) {
    return 'kesehatan';
  }
  if (ada(['gym', 'olahraga', 'lari', 'fitness', 'sepeda'])) return 'olahraga';
  if (ada(['film', 'bioskop', 'musik', 'konser', 'hiburan'])) return 'hiburan';
  if (ada(['sekolah', 'kuliah', 'kursus', 'pendidikan', 'les'])) {
    return 'pendidikan';
  }
  if (ada(['kucing', 'anjing', 'hewan', 'pet'])) return 'hewan';
  if (ada(['anak', 'bayi', 'susu', 'popok'])) return 'anak';
  if (ada(['tabungan', 'nabung', 'investasi', 'emas'])) return 'tabungan';
  if (ada(['gaji', 'salary', 'bonus', 'thr'])) return 'gaji';
  if (ada(['jualan', 'usaha', 'bisnis', 'toko'])) return 'jualan';
  if (ada(['hadiah', 'kado', 'gift'])) return 'hadiah';
  if (ada(['kerja', 'kantor'])) return 'kerja';
  if (ada(['belanja', 'shopping', 'shopee', 'tokopedia'])) return 'belanja';
  return 'lainnya';
}
/// Palet terkurasi pocket kustom: pilih satu pasangan, warna ikon
/// dan latar pastelnya otomatis mengikuti pasangan itu.
const pilihanPasanganPocket = <PasanganWarna>[
  PasanganWarna(Color(0xFFF39A18), Color(0xFFFCE9C8)),
  PasanganWarna(Color(0xFF399BE5), Color(0xFFDDEFFA)),
  PasanganWarna(Color(0xFFE66F86), Color(0xFFF8E2E7)),
  PasanganWarna(Color(0xFFE9B91E), Color(0xFFFBF3D0)),
  PasanganWarna(Color(0xFF25B985), Color(0xFFDDF4E9)),
  PasanganWarna(Color(0xFF9671D7), Color(0xFFECE5F7)),
  PasanganWarna(Color(0xFF16B65B), Color(0xFFDDF4E9)),
  PasanganWarna(Color(0xFF5B8DEF), Color(0xFFE1EAFC)),
  PasanganWarna(Color(0xFF14B8A6), Color(0xFFD7F5F0)),
  PasanganWarna(Color(0xFFB07D4F), Color(0xFFF3E7DA)),
  PasanganWarna(Color(0xFF64748B), Color(0xFFE8EDF2)),
  PasanganWarna(Color(0xFFE05252), Color(0xFFFBE3E3)),
  PasanganWarna(Color(0xFFF2B705), Color(0xFFFFF3C4)),
  PasanganWarna(Color(0xFF65A30D), Color(0xFFECFCCB)),
  PasanganWarna(Color(0xFFEC4899), Color(0xFFFCE7F3)),
  PasanganWarna(Color(0xFFD946EF), Color(0xFFFAE8FF)),
  PasanganWarna(Color(0xFFC2703D), Color(0xFFFBEEDD)),
  PasanganWarna(Color(0xFFF97316), Color(0xFFFFEDD5)),
];

/// Pasangan untuk warna pocket tersimpan. Warna lama di luar palet
/// tetap dipakai: latar pastelnya diturunkan otomatis dari warna ikon.
PasanganWarna pasanganUntukWarna(Color warna) {
  for (final pasangan in pilihanPasanganPocket) {
    if (pasangan.ikon == warna) return pasangan;
  }
  return PasanganWarna(
      warna, Color.lerp(warna, Colors.white, 0.84) ?? warna);
}
IconData ikonKategori(String k, [String? jenis]) =>
    pilihanIkonPocket[cariPocket(k, jenis)?.ikon] ??
    _ikonKategori[k] ??
    Icons.receipt_long;
Color warnaKategori(String k, [String? jenis]) =>
    pasanganKategori(k, jenis).ikon;

/// Latar pastel pasangan warna ikon kategori/pocket.
Color latarKategori(String k, [String? jenis]) =>
    pasanganKategori(k, jenis).latar;

PasanganWarna pasanganKategori(String k, [String? jenis]) {
  final p = cariPocket(k, jenis);
  if (p != null) return pasanganUntukWarna(Color(p.warna));
  return _pasanganKategori[k] ??
      const PasanganWarna(Color(0xFF7FA08E), Color(0xFFE6ECE8));
}

/// Lingkaran ikon pastel gaya referensi di atas tema dark green
/// premium: tidak aktif = lingkaran pastel lembut + glyph pekat
/// warna-warni; aktif/terpilih = lingkaran solid warna kategori +
/// glyph putih + bayangan berwarna (seperti ikon minuman terpilih
/// di referensi). Dipakai konsisten di grid kategori, daftar
/// transaksi, detail kategori, diagram, dan konfirmasi notifikasi.
class LingkaranIkonPastel extends StatelessWidget {
  const LingkaranIkonPastel({
    super.key,
    required this.ikon,
    required this.pasangan,
    this.ukuran = 48,
    this.aktif = false,
  });
  final IconData ikon;
  final PasanganWarna pasangan;
  final double ukuran;
  final bool aktif;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOutCubic,
      width: ukuran,
      height: ukuran,
      decoration: BoxDecoration(
        color: aktif ? pasangan.ikon : pasangan.latar,
        shape: BoxShape.circle,
        border: Border.all(
          color: aktif
              ? Colors.white.withValues(alpha: 0.85)
              : pasangan.ikon.withValues(alpha: 0.16),
          width: aktif ? 2.2 : 1,
        ),
        boxShadow: [
          BoxShadow(
            color: pasangan.ikon.withValues(alpha: aktif ? 0.42 : 0.16),
            blurRadius: aktif ? 14 : 7,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Icon(
        ikon,
        color: aktif ? Colors.white : pasangan.ikon,
        size: ukuran * 0.52,
      ),
    );
  }
}

/// [LingkaranIkonPastel] untuk kategori/pocket berdasarkan nama.
class LingkaranIkonKategori extends StatelessWidget {
  const LingkaranIkonKategori({
    super.key,
    required this.kategori,
    this.jenis,
    this.ukuran = 48,
    this.aktif = false,
  });
  final String kategori;
  final String? jenis;
  final double ukuran;
  final bool aktif;

  @override
  Widget build(BuildContext context) => LingkaranIkonPastel(
        ikon: ikonKategori(kategori, jenis),
        pasangan: pasanganKategori(kategori, jenis),
        ukuran: ukuran,
        aktif: aktif,
      );
}

String namaKategoriBaru(String? k) {
  switch (k) {
    case 'Makan & Minum':
      return 'Makanan & Minuman';
    case 'beli bensin':
    case 'bayar parkir':
      return 'Transportasi';
    default:
      return (k != null && kategoriPengeluaran.contains(k)) ? k : 'Lainnya';
  }
}

/// Angka rupiah yang menghitung naik/turun halus saat nilai berubah.
/// Saat mode privasi aktif tampil topeng 'Rp ••••' dengan animasi
/// fade+geser; saat dibuka lagi angka menghitung naik dari nol.
class AngkaAnimasi extends StatelessWidget {
  const AngkaAnimasi(this.nilai, {super.key, this.gaya, this.awalan = ''});
  final int nilai;
  final TextStyle? gaya;
  final String awalan;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: nominalTersembunyi,
      builder: (_, tersembunyi, __) => AnimatedSwitcher(
        duration: const Duration(milliseconds: 320),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (child, anim) => FadeTransition(
          opacity: anim,
          child: SlideTransition(
            position: Tween(
                    begin: const Offset(0, 0.35), end: Offset.zero)
                .animate(anim),
            child: child,
          ),
        ),
        child: tersembunyi
            ? Text('$awalan$nominalTopeng',
                key: const ValueKey('topeng'), style: gaya)
            : TweenAnimationBuilder<double>(
                key: const ValueKey('angka'),
                tween: Tween(begin: 0, end: nilai.toDouble()),
                duration: const Duration(milliseconds: 800),
                curve: Curves.easeOutCubic,
                builder: (_, v, __) =>
                    Text('$awalan${rp(v.round())}', style: gaya),
              ),
      ),
    );
  }
}

/// Item yang muncul halus berurutan (fade + geser naik).
class Muncul extends StatefulWidget {
  const Muncul({super.key, required this.indeks, required this.child});
  final int indeks;
  final Widget child;
  @override
  State<Muncul> createState() => _MunculState();
}

class _MunculState extends State<Muncul>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 450));
  late final Animation<double> _a =
      CurvedAnimation(parent: _c, curve: Curves.easeOutCubic);

  @override
  void initState() {
    super.initState();
    Future.delayed(Duration(milliseconds: 60 * widget.indeks), () {
      if (mounted) _c.forward();
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _a,
      child: SlideTransition(
        position: Tween(begin: const Offset(0, 0.08), end: Offset.zero)
            .animate(_a),
        child: widget.child,
      ),
    );
  }
}

/// Rute halaman fade + geser naik halus.
Route<T> ruteHalus<T>(Widget halaman) {
  return PageRouteBuilder<T>(
    transitionDuration: const Duration(milliseconds: 350),
    reverseTransitionDuration: const Duration(milliseconds: 250),
    pageBuilder: (_, __, ___) => halaman,
    transitionsBuilder: (_, anim, __, child) {
      final kurva = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: kurva,
        child: SlideTransition(
          position:
              Tween(begin: const Offset(0, 0.05), end: Offset.zero)
                  .animate(kurva),
          child: child,
        ),
      );
    },
  );
}

class GreenWalletApp extends StatefulWidget {
  const GreenWalletApp({super.key});
  @override
  State<GreenWalletApp> createState() => _GreenWalletAppState();
}

class _GreenWalletAppState extends State<GreenWalletApp>
    with WidgetsBindingObserver {
  bool _gelap = true; // bawaan dark green premium mockup
  bool _masuk = false;
  bool _tamu = false;
  bool _terkunci = false;
  DateTime? _keLatarPada;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    KunciAplikasi.pinAktif().then((aktif) {
      if (mounted && aktif) setState(() => _terkunci = true);
    });
    Db.ambilPengaturan('mode_gelap').then((v) {
      if (mounted && v == '0') setState(() => _gelap = false);
    });
    // Sudah login dari sesi sebelumnya: langsung masuk + sinkron.
    if (Cloud.pengguna != null) {
      _masuk = true;
      unawaited(Cloud.sinkronkan());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _keLatarPada = DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      final sejak = _keLatarPada;
      _keLatarPada = null;
      // Kunci lagi hanya bila aplikasi di latar >60 detik, supaya
      // prompt biometrik/pindah aplikasi sebentar tidak mengunci.
      if (sejak != null &&
          DateTime.now().difference(sejak).inSeconds > 60) {
        KunciAplikasi.pinAktif().then((aktif) {
          if (mounted && aktif) setState(() => _terkunci = true);
        });
      }
    }
  }

  void _ubahGelap(bool v) {
    setState(() => _gelap = v);
    Db.simpanPengaturan('mode_gelap', v ? '1' : '0');
  }

  ThemeData _tema(Brightness b) {
    final gelap = b == Brightness.dark;
    final latar = gelap ? _latarGelap : _latarTerang;
    final kartu = gelap ? _kartuGelap : _kartuTerang;
    final teks = gelap ? _teksGelap : _teksTerang;
    final redup = gelap
        ? const Color(0xFFA9C6B6)
        : const Color(0xFF5F7D6E);
    final tepi = gelap
        ? _mint.withValues(alpha: 0.22)
        : _hijauGelap.withValues(alpha: 0.14);
    final utama = gelap ? _hijau : const Color(0xFF0E9F52);
    final skema = ColorScheme.fromSeed(
      seedColor: _hijau,
      brightness: b,
    ).copyWith(
      primary: utama,
      onPrimary: gelap ? const Color(0xFF052E1B) : Colors.white,
      secondary: _mint,
      onSecondary: const Color(0xFF052E1B),
      surface: kartu,
      onSurface: teks,
      onSurfaceVariant: redup,
      outline: tepi,
      outlineVariant: tepi,
      error: _merah,
    );
    final teksDasar = ThemeData(brightness: b).textTheme;
    return ThemeData(
      brightness: b,
      colorScheme: skema,
      scaffoldBackgroundColor: latar,
      useMaterial3: true,
      textTheme: teksDasar
          .apply(bodyColor: teks, displayColor: teks)
          .copyWith(
            headlineSmall: teksDasar.headlineSmall?.copyWith(
                fontWeight: FontWeight.w800, letterSpacing: -0.4),
            titleLarge: teksDasar.titleLarge?.copyWith(
                fontWeight: FontWeight.w800, letterSpacing: -0.3),
            titleMedium: teksDasar.titleMedium
                ?.copyWith(fontWeight: FontWeight.w700),
            bodyMedium: teksDasar.bodyMedium?.copyWith(height: 1.35),
          ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: kartu,
        shadowColor: Colors.black.withValues(alpha: 0.25),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(26),
          side: BorderSide(color: tepi),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: kartu,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(28),
          side: BorderSide(color: tepi),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: kartu,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(32)),
        ),
      ),
      bottomAppBarTheme: BottomAppBarThemeData(
        color: kartu,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
      ),
      dividerTheme: DividerThemeData(color: tepi, thickness: 1),
      listTileTheme: ListTileThemeData(
        iconColor: utama,
        textColor: teks,
        subtitleTextStyle: TextStyle(color: redup, fontSize: 13),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: gelap
            ? const Color(0xFF0A2E20)
            : const Color(0xFFF2FAF5),
        hintStyle: TextStyle(color: redup.withValues(alpha: 0.7)),
        labelStyle: TextStyle(color: redup),
        prefixStyle: TextStyle(color: teks, fontWeight: FontWeight.bold),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: tepi),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: tepi),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: utama, width: 1.6),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: gelap
            ? const Color(0xFF0A2E20)
            : const Color(0xFFF2FAF5),
        selectedColor: utama,
        side: BorderSide(color: tepi),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999)),
        labelStyle: TextStyle(color: teks, fontWeight: FontWeight.w600),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: utama,
          foregroundColor:
              gelap ? const Color(0xFF052E1B) : Colors.white,
          padding: const EdgeInsets.symmetric(
              horizontal: 22, vertical: 16),
          textStyle:
              const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(999)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: teks,
          side: BorderSide(color: tepi),
          padding: const EdgeInsets.symmetric(
              horizontal: 22, vertical: 16),
          textStyle:
              const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(999)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(foregroundColor: utama),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
            (st) => st.contains(WidgetState.selected)
                ? const Color(0xFF052E1B)
                : redup),
        trackColor: WidgetStateProperty.resolveWith(
            (st) => st.contains(WidgetState.selected)
                ? utama
                : tepi),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor:
            gelap ? const Color(0xFF0E4030) : const Color(0xFF0A2E1F),
        contentTextStyle: const TextStyle(color: _teksGelap),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18)),
      ),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: utama,
        foregroundColor: gelap ? const Color(0xFF052E1B) : Colors.white,
        shape: const CircleBorder(),
        elevation: 4,
      ),
      progressIndicatorTheme:
          ProgressIndicatorThemeData(color: utama),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        foregroundColor: teks,
        titleTextStyle: TextStyle(
          color: teks,
          fontSize: 20,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.3,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Green Wallet',
      debugShowCheckedModeBanner: false,
      theme: _tema(Brightness.light),
      darkTheme: _tema(Brightness.dark),
      themeMode: _gelap ? ThemeMode.dark : ThemeMode.light,
      home: _terkunci
          ? LayarKunci(
              key: const ValueKey('layar-kunci'),
              terbuka: () => setState(() => _terkunci = false),
            )
          : AnimatedSwitcher(
        duration: const Duration(milliseconds: 500),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (child, anim) =>
            FadeTransition(opacity: anim, child: child),
        child: _masuk
            ? Kerangka(
                key: ValueKey('kerangka-$_tamu-${Cloud.pengguna?.uid}'),
                gelap: _gelap,
                ubahGelap: _ubahGelap,
                keluar: () async {
                  await Cloud.keluar();
                  if (mounted) {
                    setState(() {
                      _masuk = false;
                      _tamu = false;
                    });
                  }
                },
              )
            : Splash(
                key: const ValueKey('splash'),
                selesai: () => setState(() => _masuk = true),
                tamu: () => setState(() {
                  _tamu = true;
                  _masuk = true;
                }),
              ),
      ),
    );
  }
}

// ---------------------------------------------------------------- splash
class Splash extends StatefulWidget {
  const Splash({super.key, required this.selesai, required this.tamu});
  final VoidCallback selesai;
  final VoidCallback tamu;
  @override
  State<Splash> createState() => _SplashState();
}

class _SplashState extends State<Splash>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1800))
    ..forward();

  bool _proses = false;
  String? _galat;

  Future<void> _masukGoogle() async {
    setState(() {
      _proses = true;
      _galat = null;
    });
    try {
      final u = await Cloud.masukGoogle();
      if (!mounted) return;
      if (u != null) {
        widget.selesai();
      } else {
        setState(() => _proses = false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _proses = false;
        _galat = 'Gagal masuk: $e';
      });
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Animation<double> _bagian(double awal, double akhir, [Curve kurva = Curves.easeOutCubic]) {
    return CurvedAnimation(
        parent: _c,
        curve: Interval(awal, akhir, curve: kurva));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(gradient: _gradienHijau),
        child: Stack(
          children: [
            Positioned(
              top: -90,
              right: -70,
              child: _lingkaran(240, Colors.white.withValues(alpha: 0.10)),
            ),
            Positioned(
              bottom: -120,
              left: -80,
              child: _lingkaran(300, Colors.white.withValues(alpha: 0.08)),
            ),
            SafeArea(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 36),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      ScaleTransition(
                        scale: Tween(begin: 0.4, end: 1.0).animate(
                            _bagian(0, 0.55, Curves.easeOutBack)),
                        child: FadeTransition(
                          opacity: _bagian(0, 0.4),
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Container(
                                width: 170,
                                height: 125,
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(28),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black
                                          .withValues(alpha: 0.18),
                                      blurRadius: 28,
                                      offset: const Offset(0, 14),
                                    ),
                                  ],
                                ),
                                child: const Icon(
                                  Icons.account_balance_wallet,
                                  size: 84,
                                  color: _hijau,
                                ),
                              ),
                              Positioned(
                                right: -14,
                                top: 38,
                                child: Container(
                                  width: 52,
                                  height: 34,
                                  decoration: BoxDecoration(
                                    color: _hijau,
                                    borderRadius: BorderRadius.circular(17),
                                  ),
                                  child: const Center(
                                    child: CircleAvatar(
                                      radius: 7,
                                      backgroundColor: Color(0xFFE9B91E),
                                    ),
                                  ),
                                ),
                              ),
                              Positioned(
                                left: -26,
                                bottom: -22,
                                child: ScaleTransition(
                                  scale: Tween(begin: 0.0, end: 1.0).animate(
                                      _bagian(0.25, 0.7, Curves.easeOutBack)),
                                  child: Container(
                                    width: 72,
                                    height: 72,
                                    decoration: const BoxDecoration(
                                      color: Color(0xFFE9B91E),
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Center(
                                      child: Text('Rp',
                                          style: TextStyle(
                                              fontSize: 24,
                                              fontWeight: FontWeight.bold,
                                              color: Color(0xFF8A6100))),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 64),
                      FadeTransition(
                        opacity: _bagian(0.35, 0.75),
                        child: SlideTransition(
                          position: Tween(
                                  begin: const Offset(0, 0.35),
                                  end: Offset.zero)
                              .animate(_bagian(0.35, 0.8)),
                          child: const Column(
                            children: [
                              Text('Green Wallet',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 38,
                                      fontWeight: FontWeight.bold)),
                              SizedBox(height: 10),
                              Text(
                                'Catatan Keuangan Harian\nLebih Mudah & Terorganisir',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    height: 1.35),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 56),
                      FadeTransition(
                        opacity: _bagian(0.6, 1),
                        child: Column(
                          children: [
                            FilledButton.icon(
                              onPressed: _proses ? null : _masukGoogle,
                              style: FilledButton.styleFrom(
                                backgroundColor: Colors.white,
                                foregroundColor: _hijauGelap,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 32, vertical: 15),
                                shape: RoundedRectangleBorder(
                                    borderRadius:
                                        BorderRadius.circular(28)),
                              ),
                              icon: _proses
                                  ? const SizedBox(
                                      width: 20,
                                      height: 20,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2.5,
                                          color: _hijauGelap),
                                    )
                                  : const Icon(Icons.login),
                              label: Text(
                                  _proses
                                      ? 'Masuk & sinkron...'
                                      : 'Masuk dengan Google',
                                  style: const TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.bold)),
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              'Catatan tersimpan di akun Gmail kamu,\n'
                              'aman saat ganti HP.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  color: Colors.white, fontSize: 13),
                            ),
                            TextButton(
                              onPressed: _proses ? null : widget.tamu,
                              child: const Text(
                                'Lanjut tanpa akun (hanya di HP ini)',
                                style: TextStyle(color: Colors.white),
                              ),
                            ),
                            if (_galat != null)
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Text(_galat!,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                        color: Color(0xFFFFCDD2),
                                        fontSize: 12.5)),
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
    );
  }

  Widget _lingkaran(double ukuran, Color warna) => Container(
        width: ukuran,
        height: ukuran,
        decoration: BoxDecoration(color: warna, shape: BoxShape.circle),
      );
}

// ---------------------------------------------------------------- kerangka
class Kerangka extends StatefulWidget {
  const Kerangka({
    super.key,
    required this.gelap,
    required this.ubahGelap,
    required this.keluar,
  });
  final bool gelap;
  final ValueChanged<bool> ubahGelap;
  final VoidCallback keluar;
  @override
  State<Kerangka> createState() => _KerangkaState();
}

class _KerangkaState extends State<Kerangka> {
  int _tab = 0;
  bool _memuat = true;
  List<Transaksi> _semua = [];
  DateTime _bulan = DateTime(DateTime.now().year, DateTime.now().month);
  int _anggaran = 0;
  bool _notifikasi = true;
  TimeOfDay _jamPengingat = const TimeOfDay(hour: 20, minute: 0);
  bool _notifAnggaran = true;
  bool _tersembunyi = true;
  bool _bacaNotif = false;
  bool _izinNotif = false;
  List<DrafNotif> _drafNotif = [];
  Uint8List? _fotoProfil;

  @override
  void initState() {
    super.initState();
    _muat();
    // Tarik data cloud lalu muat ulang tampilan.
    Cloud.sinkronkan().then((_) {
      if (mounted) _muat();
    });
  }

  Future<void> _muat() async {
    await Db.muatPocketCache();
    final data = await Db.semua();
    final anggaran = await Db.ambilPengaturan('anggaran');
    final notif = await Db.ambilPengaturan('notifikasi');
    final jamTeks = await Db.ambilPengaturan('notif_jam');
    final notifAnggaran = await Db.ambilPengaturan('notif_anggaran');
    final tersembunyi = await Db.ambilPengaturan('nominal_tersembunyi');
    final foto = await Db.ambilFotoProfil();
    final bacaNotif = await Db.ambilPengaturan('baca_notif') == '1';
    await BacaNotif.aturAktif(bacaNotif);
    final statusNotif = await BacaNotif.status();
    var drafNotif = <DrafNotif>[];
    if (bacaNotif && statusNotif.izin) {
      final diproses = await Db.notifDiproses();
      final terlihat = <String>{};
      for (final n in await BacaNotif.ambilAntrean()) {
        if (diproses.contains(n.id)) continue;
        final draf = ParserNotif.parse(n);
        if (draf == null) continue;
        // Dedupe antar-app: bank + e-wallet sering memberi tahu
        // transaksi yang sama. Kunci: jenis+nominal+merchant
        // dalam jendela 10 menit yang sama.
        final kunci = '${draf.jenis}|${draf.jumlah}|'
            '${draf.merchant.toLowerCase()}|'
            '${n.waktu.millisecondsSinceEpoch ~/ 600000}';
        if (!terlihat.add(kunci)) continue;
        drafNotif.add(draf);
      }
    }
    if (!mounted) return;
    setState(() {
      _semua = data;
      _anggaran = int.tryParse(anggaran ?? '') ?? 0;
      _notifikasi = notif != '0';
      final bagianJam = (jamTeks ?? '20:00').split(':');
      final jam = int.tryParse(bagianJam.first) ?? 20;
      final menit =
          bagianJam.length > 1 ? int.tryParse(bagianJam[1]) ?? 0 : 0;
      _jamPengingat = TimeOfDay(
          hour: jam.clamp(0, 23), minute: menit.clamp(0, 59));
      _notifAnggaran = notifAnggaran != '0';
      _tersembunyi = tersembunyi != '0';
      nominalTersembunyi.value = _tersembunyi;
      _bacaNotif = bacaNotif;
      _izinNotif = statusNotif.izin;
      _drafNotif = drafNotif;
      _fotoProfil = foto.terhapus ? null : decodeFotoProfil(foto.base64);
      _memuat = false;
    });
    unawaited(_jadwalkanPengingat());
  }

  int get _pengeluaranBulanBerjalan {
    final kini = DateTime.now();
    return _semua
        .where((t) =>
            !t.masuk &&
            t.tanggal.year == kini.year &&
            t.tanggal.month == kini.month)
        .fold(0, (s, t) => s + t.jumlah);
  }

  Future<void> _jadwalkanPengingat() => Pengingat.jadwalkanUlang(
        aktif: _notifikasi,
        jam: _jamPengingat.hour,
        menit: _jamPengingat.minute,
        pengingatAnggaran: _notifAnggaran,
        pengeluaranBulanIni: _pengeluaranBulanBerjalan,
        anggaran: _anggaran,
      );

  List<Transaksi> get _bulanIni => _semua
      .where((t) =>
          t.tanggal.year == _bulan.year && t.tanggal.month == _bulan.month)
      .toList();

  int _total(List<Transaksi> d, bool masuk) =>
      d.where((t) => t.masuk == masuk).fold(0, (s, t) => s + t.jumlah);

  Future<void> _bukaTambah({Transaksi? awal, String jenis = 'pengeluaran'}) async {
    final hasil = await Navigator.push<bool>(
      context,
      ruteHalus(TambahTransaksi(awal: awal, jenisAwal: jenis)),
    );
    if (hasil == true) _muat();
  }

  Future<void> _scan() async {
    final draf = await scanStruk(context);
    if (draf == null || !mounted) return;
    await _bukaTambah(awal: draf);
  }

  Future<void> _ubahTersembunyi(bool v) async {
    setState(() => _tersembunyi = v);
    nominalTersembunyi.value = v;
    await Db.simpanPengaturan('nominal_tersembunyi', v ? '1' : '0');
  }

  Future<void> _ubahBacaNotif(bool v) async {
    if (v) {
      final yakin = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Baca notifikasi transaksi?'),
          content: const Text(
              'Green Wallet akan membaca notifikasi HANYA dari '
              'aplikasi bank/dompet digital (BCA, BRI, Mandiri, BNI, '
              'DANA, OVO, GoPay, ShopeePay, dll) untuk mendeteksi '
              'nominal transaksi.\n\n'
              'Isi notifikasi hanya tersimpan lokal di HP ini, '
              'tidak dikirim ke internet, dan TIDAK disimpan otomatis '
              '— kamu tetap memeriksa dan menekan Simpan sendiri.\n\n'
              'Android akan membuka Pengaturan Akses Notifikasi; '
              'aktifkan Green Wallet di sana. Matikan kapan saja '
              'dari Pengaturan aplikasi ini.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Batal')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Lanjut ke Pengaturan HP')),
          ],
        ),
      );
      if (yakin != true || !mounted) return;
      setState(() => _bacaNotif = true);
      await Db.simpanPengaturan('baca_notif', '1', keCloud: false);
      await BacaNotif.aturAktif(true);
      await BacaNotif.bukaPengaturanAkses();
    } else {
      setState(() {
        _bacaNotif = false;
        _drafNotif = [];
      });
      await Db.simpanPengaturan('baca_notif', '0', keCloud: false);
      await BacaNotif.aturAktif(false);
      await BacaNotif.kosongkan();
    }
    if (mounted) _muat();
  }

  Future<void> _bukaKonfirmasiNotif() async {
    if (_drafNotif.isEmpty) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => KonfirmasiNotif(
        draf: _drafNotif,
        selesai: () {
          if (mounted) _muat();
        },
      ),
    );
    if (mounted) _muat();
  }

  void _pilihBulan(DateTime bulan) {
    setState(() => _bulan = DateTime(bulan.year, bulan.month));
  }

  Future<void> _ubahFotoProfil(Uint8List? bytes) async {
    setState(() => _fotoProfil = bytes);
    await Db.simpanFotoProfil(
      base64: bytes == null ? '' : base64Encode(bytes),
      cap: DateTime.now().millisecondsSinceEpoch,
      terhapus: bytes == null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final halaman = <Widget>[
      Beranda(
        bulan: _bulan,
        data: _bulanIni,
        semua: _semua,
        anggaran: _anggaran,
        pilihBulan: _pilihBulan,
        scan: _scan,
        bukaTransaksi: (t) => _bukaTambah(awal: t),
        lihatSemua: () => setState(() => _tab = 1),
        lihatDiagram: () => setState(() => _tab = 2),
        fotoProfil: _fotoProfil,
        tersembunyi: _tersembunyi,
        ubahTersembunyi: _ubahTersembunyi,
        bukaPengaturan: () => setState(() => _tab = 3),
        bukaDetail: (masuk) => Navigator.push(
          context,
          ruteHalus(DetailKategori(
            masuk: masuk,
            bulan: _bulan,
            data: _bulanIni,
            bukaTransaksi: (t) async {
              await _bukaTambah(awal: t);
            },
          )),
        ),
      ),
      Riwayat(
        data: _semua,
        bukaTransaksi: (t) => _bukaTambah(awal: t),
      ),
      Diagram(data: _semua),
      Pengaturan(
        gelap: widget.gelap,
        ubahGelap: widget.ubahGelap,
        notifikasi: _notifikasi,
        ubahNotifikasi: (v) async {
          if (v && !await Pengingat.mintaIzin()) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                  content: Text(
                      'Izin notifikasi ditolak. Aktifkan di '
                      'Pengaturan HP > Aplikasi > Green Wallet > '
                      'Notifikasi, lalu coba lagi.')));
            }
            return;
          }
          setState(() => _notifikasi = v);
          await Db.simpanPengaturan('notifikasi', v ? '1' : '0');
          await _jadwalkanPengingat();
        },
        jamPengingat: _jamPengingat,
        ubahJamPengingat: (jam) async {
          setState(() => _jamPengingat = jam);
          final teks = '${jam.hour.toString().padLeft(2, '0')}:'
              '${jam.minute.toString().padLeft(2, '0')}';
          await Db.simpanPengaturan('notif_jam', teks);
          await _jadwalkanPengingat();
        },
        tersembunyi: _tersembunyi,
        ubahTersembunyi: _ubahTersembunyi,
        notifAnggaran: _notifAnggaran,
        ubahNotifAnggaran: (v) async {
          setState(() => _notifAnggaran = v);
          await Db.simpanPengaturan('notif_anggaran', v ? '1' : '0');
          await _jadwalkanPengingat();
        },
        anggaran: _anggaran,
        ubahAnggaran: (v) async {
          setState(() => _anggaran = v);
          await Db.simpanPengaturan('anggaran', '$v');
          await _jadwalkanPengingat();
        },
        data: _semua,
        keluar: widget.keluar,
        fotoProfil: _fotoProfil,
        ubahFotoProfil: _ubahFotoProfil,
        muatUlang: _muat,
        bacaNotif: _bacaNotif,
        izinNotif: _izinNotif,
        jumlahDrafNotif: _drafNotif.length,
        ubahBacaNotif: _ubahBacaNotif,
        bukaKonfirmasiNotif: _bukaKonfirmasiNotif,
      ),
    ];

    return Scaffold(
      body: _memuat
          ? const Center(child: CircularProgressIndicator(color: _hijau))
          : Column(
              children: [
                if (_drafNotif.isNotEmpty)
                  SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                      child: Material(
                        color: _kartuGelap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(24),
                          side: BorderSide(
                              color: _mint.withValues(alpha: 0.35)),
                        ),
                        child: ListTile(
                          leading: const Icon(
                              Icons.notifications_active,
                              color: _mint),
                          title: Text(
                              '${_drafNotif.length} transaksi dari '
                              'notifikasi menunggu konfirmasi',
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold)),
                          subtitle: const Text(
                              'Periksa dulu — belum tersimpan',
                              style: TextStyle(color: Colors.white70)),
                          trailing: const Icon(Icons.chevron_right,
                              color: Colors.white),
                          onTap: _bukaKonfirmasiNotif,
                        ),
                      ),
                    ),
                  ),
                Expanded(
                  child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 380),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: SlideTransition(
                  position: Tween(
                          begin: const Offset(0.04, 0), end: Offset.zero)
                      .animate(anim),
                  child: child,
                ),
              ),
                    child: KeyedSubtree(
                        key: ValueKey(_tab), child: halaman[_tab]),
                  ),
                ),
              ],
            ),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _bukaTambah(),
        shape: const CircleBorder(),
        child: const Icon(Icons.add, size: 30),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerDocked,
      bottomNavigationBar: BottomAppBar(
        height: 74,
        shape: const CircularNotchedRectangle(),
        notchMargin: 8,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _itemNav(0, Icons.home, 'Beranda'),
            _itemNav(1, Icons.history, 'Riwayat'),
            const SizedBox(width: 56),
            _itemNav(2, Icons.bar_chart, 'Diagram'),
            _itemNav(3, Icons.settings, 'Pengaturan'),
          ],
        ),
      ),
    );
  }

  Widget _itemNav(int indeks, IconData ikon, String label) {
    final aktif = _tab == indeks;
    final warna = aktif ? _hijau : Color(0xFF7FA08E);
    return InkWell(
      onTap: () => setState(() => _tab = indeks),
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedScale(
              scale: aktif ? 1.18 : 1.0,
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeOutBack,
              child: Icon(ikon, color: warna, size: 24),
            ),
            Text(label,
                style: TextStyle(
                    color: warna,
                    fontSize: 11,
                    fontWeight:
                        aktif ? FontWeight.bold : FontWeight.normal)),
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOutCubic,
              margin: const EdgeInsets.only(top: 2),
              width: aktif ? 18 : 0,
              height: 3,
              decoration: BoxDecoration(
                  color: _hijau, borderRadius: BorderRadius.circular(2)),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- beranda
class Beranda extends StatelessWidget {
  const Beranda({
    super.key,
    required this.bulan,
    required this.data,
    required this.semua,
    required this.anggaran,
    required this.pilihBulan,
    required this.scan,
    required this.bukaTransaksi,
    required this.lihatSemua,
    required this.lihatDiagram,
    required this.bukaDetail,
    required this.fotoProfil,
    required this.tersembunyi,
    required this.ubahTersembunyi,
    required this.bukaPengaturan,
  });
  final DateTime bulan;
  final List<Transaksi> data;
  final List<Transaksi> semua;
  final int anggaran;
  final ValueChanged<DateTime> pilihBulan;
  final VoidCallback scan;
  final ValueChanged<Transaksi> bukaTransaksi;
  final VoidCallback lihatSemua;
  final VoidCallback lihatDiagram;
  final ValueChanged<bool> bukaDetail;
  final Uint8List? fotoProfil;
  final bool tersembunyi;
  final ValueChanged<bool> ubahTersembunyi;
  final VoidCallback bukaPengaturan;

  @override
  Widget build(BuildContext context) {
    final pemasukan =
        data.where((t) => t.masuk).fold(0, (s, t) => s + t.jumlah);
    final pengeluaran =
        data.where((t) => !t.masuk).fold(0, (s, t) => s + t.jumlah);
    final saldo = pemasukan - pengeluaran;
    final terbaru = semua.take(5).toList();
    final gelap = Theme.of(context).brightness == Brightness.dark;

    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 110),
        children: [
          Muncul(
            indeks: 0,
            child: Row(
              children: [
                AvatarProfil(
                  bytes: fotoProfil,
                  radius: 25,
                  onTap: bukaPengaturan,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Halo, ${Cloud.pengguna?.displayName?.split(' ').first ?? 'Pengguna'}! 👋',
                          style: const TextStyle(
                              fontSize: 18, fontWeight: FontWeight.bold)),
                      const Text('Semoga harimu menyenangkan',
                          style: TextStyle(color: Color(0xFF7FA08E), fontSize: 12)),
                    ],
                  ),
                ),
                Container(
                  decoration: BoxDecoration(
                    color: gelap ? _kartuGelap : _kartuTerang,
                    shape: BoxShape.circle,
                    border: Border.all(
                        color: _hijau.withValues(alpha: 0.25)),
                  ),
                  child: IconButton(
                    tooltip: tersembunyi
                        ? 'Tampilkan nominal'
                        : 'Sembunyikan nominal',
                    onPressed: () => ubahTersembunyi(!tersembunyi),
                    icon: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 300),
                      switchInCurve: Curves.easeOutBack,
                      transitionBuilder: (child, anim) => FadeTransition(
                        opacity: anim,
                        child: ScaleTransition(scale: anim, child: child),
                      ),
                      child: Icon(
                        tersembunyi
                            ? Icons.visibility_off_rounded
                            : Icons.visibility_rounded,
                        key: ValueKey(tersembunyi),
                        color: tersembunyi ? _hijau : null,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Container(
                  decoration: BoxDecoration(
                    color: gelap ? _kartuGelap : _kartuTerang,
                    shape: BoxShape.circle,
                    border: Border.all(
                        color: _hijau.withValues(alpha: 0.25)),
                  ),
                  child: IconButton(
                    icon: const Icon(Icons.notifications_none_rounded),
                    tooltip: 'Pengaturan pengingat',
                    onPressed: bukaPengaturan,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Muncul(
            indeks: 1,
            child: _ChipBulan(
              bulan: bulan,
              gelap: gelap,
              onTap: () => _bukaPemilihBulan(context),
            ),
          ),
          const SizedBox(height: 14),
          Muncul(
            indeks: 2,
            child: Container(
              decoration: BoxDecoration(
                gradient: _gradienHijau,
                borderRadius: BorderRadius.circular(24),
                boxShadow: [
                  BoxShadow(
                      color: _hijau.withValues(alpha: 0.35),
                      blurRadius: 18,
                      offset: const Offset(0, 10)),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: Stack(
                children: [
                  Positioned(
                    right: -34,
                    top: -42,
                    child: Container(
                      width: 118,
                      height: 118,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white.withValues(alpha: 0.10),
                      ),
                    ),
                  ),
                  Positioned(
                    right: 28,
                    bottom: -54,
                    child: Container(
                      width: 92,
                      height: 92,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white.withValues(alpha: 0.07),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.calendar_month_rounded,
                                color: Colors.white, size: 14),
                            const SizedBox(width: 5),
                            Text(labelBulan(bulan),
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700)),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          onTap: () => bukaDetail(true),
                          child: _ringkasKartu('Pemasukan', pemasukan,
                              Icons.arrow_circle_up),
                        ),
                      ),
                      Container(
                          width: 1,
                          height: 44,
                          color: Colors.white.withValues(alpha: 0.35)),
                      Expanded(
                        child: InkWell(
                          onTap: () => bukaDetail(false),
                          child: Padding(
                            padding: const EdgeInsets.only(left: 16),
                            child: _ringkasKartu('Pengeluaran', pengeluaran,
                                Icons.arrow_circle_down),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: const Icon(Icons.account_balance_wallet,
                            color: Colors.white),
                      ),
                      const SizedBox(width: 12),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Saldo Saat Ini',
                              style: TextStyle(color: Colors.white70)),
                          AngkaAnimasi(saldo,
                              gaya: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 26,
                                  fontWeight: FontWeight.bold)),
                        ],
                      ),
                    ],
                  ),
                  if (anggaran > 0) ...[
                    const SizedBox(height: 16),
                    ValueListenableBuilder<bool>(
                      valueListenable: nominalTersembunyi,
                      builder: (_, __, ___) => Row(
                        mainAxisAlignment:
                            MainAxisAlignment.spaceBetween,
                        children: [
                          Text('Anggaran ${rpTampil(anggaran)}',
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                          Text(
                              '${persenTampil((pengeluaran / anggaran * 100).clamp(0, 999).toDouble())} terpakai',
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(
                            begin: 0,
                            end: tersembunyi
                                ? 0.0
                                : (pengeluaran / anggaran)
                                    .clamp(0.0, 1.0)),
                        duration: const Duration(milliseconds: 900),
                        curve: Curves.easeOutCubic,
                        builder: (_, v, __) => LinearProgressIndicator(
                          value: v,
                          minHeight: 9,
                          backgroundColor:
                              Colors.white.withValues(alpha: 0.3),
                          color: pengeluaran > anggaran
                              ? const Color(0xFFE9B91E)
                              : Colors.white,
                        ),
                      ),
                    ),
                  ],
                ],
                    ),
                  ),
                ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Muncul(
            indeks: 3,
            child: OutlinedButton.icon(
              onPressed: scan,
              icon: const Icon(Icons.document_scanner),
              label: const Text('Pindai Struk — otomatis terhitung'),
              style: OutlinedButton.styleFrom(
                foregroundColor: _hijau,
                side: const BorderSide(color: _hijau, width: 1.4),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
            ),
          ),
          const SizedBox(height: 20),
          Muncul(
            indeks: 4,
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text('Tren Keuangan Bulan Ini',
                              style: TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.bold)),
                        ),
                        TextButton(
                            onPressed: lihatDiagram,
                            child: const Text('Lihat Detail ›')),
                      ],
                    ),
                    const Row(
                      children: [
                        _Legenda(warna: _hijau, label: 'Pemasukan'),
                        SizedBox(width: 18),
                        _Legenda(warna: _oranye, label: 'Pengeluaran'),
                      ],
                    ),
                    const SizedBox(height: 14),
                    TrenBatang(data: data, gelap: gelap),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
          Muncul(
            indeks: 5,
            child: Row(
              children: [
                const Expanded(
                  child: Text('Transaksi Terbaru',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                ),
                TextButton(
                    onPressed: lihatSemua, child: const Text('Lihat Semua ›')),
              ],
            ),
          ),
          if (terbaru.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(
                  child: Text(
                      'Belum ada transaksi. Ketuk tombol + atau pindai struk.')),
            )
          else
            for (var i = 0; i < terbaru.length; i++)
              Muncul(
                indeks: 6 + i,
                child: ItemTransaksi(
                    transaksi: terbaru[i],
                    onTap: () => bukaTransaksi(terbaru[i])),
              ),
        ],
      ),
    );
  }


  Future<void> _bukaPemilihBulan(BuildContext context) async {
    final terpilih = await showModalBottomSheet<DateTime>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _LembarPemilihBulan(bulanAwal: bulan),
    );
    if (terpilih != null) pilihBulan(terpilih);
  }

  Widget _ringkasKartu(String label, int nilai, IconData ikon) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 4),
        Row(
          children: [
            Icon(ikon, color: Colors.white, size: 18),
            const SizedBox(width: 5),
            Flexible(
              child: AngkaAnimasi(nilai,
                  gaya: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ],
    );
  }
}


/// Chip kalender di beranda: ketuk untuk memilih bulan, tanpa panah geser.
class _ChipBulan extends StatelessWidget {
  const _ChipBulan({
    required this.bulan,
    required this.gelap,
    required this.onTap,
  });
  final DateTime bulan;
  final bool gelap;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sekarang = DateTime.now();
    final bulanIni =
        bulan.year == sekarang.year && bulan.month == sekarang.month;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Ink(
          padding: const EdgeInsets.fromLTRB(8, 8, 14, 8),
          decoration: BoxDecoration(
            color: gelap ? _kartuGelap : Colors.white,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: _hijau.withValues(alpha: 0.35)),
            boxShadow: [
              BoxShadow(
                color: _hijau.withValues(alpha: gelap ? 0.12 : 0.16),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: const BoxDecoration(
                  gradient: _gradienHijau,
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.calendar_month_rounded,
                    color: Colors.white, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 280),
                      transitionBuilder: (child, anim) => FadeTransition(
                        opacity: anim,
                        child: SlideTransition(
                          position: Tween(
                                  begin: const Offset(0, 0.25),
                                  end: Offset.zero)
                              .animate(anim),
                          child: child,
                        ),
                      ),
                      child: Text(
                        labelBulan(bulan),
                        key: ValueKey(labelBulan(bulan)),
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w800),
                      ),
                    ),
                    Text(
                      bulanIni
                          ? 'Bulan ini • ketuk untuk ganti bulan'
                          : 'Ketuk untuk pilih bulan lain',
                      style: const TextStyle(
                          color: Color(0xFF7FA08E), fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              if (bulanIni)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: _hijau.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Text('SEKARANG',
                      style: TextStyle(
                          color: _hijauGelap,
                          fontSize: 9,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.6)),
                ),
              const SizedBox(width: 6),
              const Icon(Icons.expand_more_rounded, color: _hijau),
            ],
          ),
        ),
      ),
    );
  }
}

/// Bottom sheet grid 12 bulan + pemilih tahun + tombol Bulan Ini.
class _LembarPemilihBulan extends StatefulWidget {
  const _LembarPemilihBulan({required this.bulanAwal});
  final DateTime bulanAwal;
  @override
  State<_LembarPemilihBulan> createState() => _LembarPemilihBulanState();
}

class _LembarPemilihBulanState extends State<_LembarPemilihBulan> {
  late int _tahun = widget.bulanAwal.year;
  static const _singkat = [
    'Jan', 'Feb', 'Mar', 'Apr', 'Mei', 'Jun',
    'Jul', 'Agu', 'Sep', 'Okt', 'Nov', 'Des',
  ];

  @override
  Widget build(BuildContext context) {
    final gelap = Theme.of(context).brightness == Brightness.dark;
    final sekarang = DateTime.now();
    return SafeArea(
      top: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        decoration: BoxDecoration(
          color: gelap ? _latarGelap : _latarTerang,
          borderRadius: BorderRadius.circular(28),
          border: Border.all(color: _hijau.withValues(alpha: 0.22)),
        ),
        child: SingleChildScrollView(
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: const BoxDecoration(
                    gradient: _gradienHijau,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.calendar_month_rounded,
                      color: Colors.white),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Pilih Bulan',
                          style: TextStyle(
                              fontSize: 19, fontWeight: FontWeight.w800)),
                      Text('Langsung ketuk bulannya, tanpa geser-geser',
                          style: TextStyle(
                              color: Color(0xFF7FA08E), fontSize: 12)),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _TombolTahun(
                  ikon: Icons.remove_rounded,
                  gelap: gelap,
                  onTap: () => setState(() => _tahun--),
                ),
                const SizedBox(width: 18),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  child: Text('$_tahun',
                      key: ValueKey(_tahun),
                      style: const TextStyle(
                          fontSize: 22, fontWeight: FontWeight.w900)),
                ),
                const SizedBox(width: 18),
                _TombolTahun(
                  ikon: Icons.add_rounded,
                  gelap: gelap,
                  onTap: () => setState(() => _tahun++),
                ),
              ],
            ),
            const SizedBox(height: 16),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: 12,
              gridDelegate:
                  const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 1.55,
              ),
              itemBuilder: (_, i) {
                final bulanKe = i + 1;
                final terpilih = widget.bulanAwal.year == _tahun &&
                    widget.bulanAwal.month == bulanKe;
                final ini = sekarang.year == _tahun &&
                    sekarang.month == bulanKe;
                return TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: Duration(milliseconds: 240 + i * 28),
                  curve: Curves.easeOutBack,
                  builder: (_, v, child) => Opacity(
                    opacity: v.clamp(0.0, 1.0),
                    child: Transform.scale(
                        scale: 0.82 + 0.18 * v, child: child),
                  ),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(18),
                      onTap: () => Navigator.pop(
                          context, DateTime(_tahun, bulanKe)),
                      child: Ink(
                        decoration: BoxDecoration(
                          gradient: terpilih ? _gradienHijau : null,
                          color: terpilih
                              ? null
                              : (gelap ? _kartuGelap : Colors.white),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: ini && !terpilih
                                ? _hijau
                                : _hijau.withValues(alpha: 0.18),
                            width: ini && !terpilih ? 1.8 : 1,
                          ),
                          boxShadow: terpilih
                              ? [
                                  BoxShadow(
                                    color:
                                        _hijau.withValues(alpha: 0.35),
                                    blurRadius: 12,
                                    offset: const Offset(0, 5),
                                  )
                                ]
                              : null,
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(_singkat[i],
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w800,
                                  color: terpilih ? Colors.white : null,
                                )),
                            const SizedBox(height: 2),
                            Text(
                              ini ? 'Bulan ini' : _namaBulan[i],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10,
                                color: terpilih
                                    ? Colors.white70
                                    : const Color(0xFF7FA08E),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () => Navigator.pop(
                  context, DateTime(sekarang.year, sekarang.month)),
              icon: const Icon(Icons.today_rounded),
              label: Text(
                  'Bulan Ini — ${_namaBulan[sekarang.month - 1]} ${sekarang.year}'),
              style: FilledButton.styleFrom(
                backgroundColor: _hijau,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
            ),
          ],
          ),
        ),
      ),
    );
  }
}

class _TombolTahun extends StatelessWidget {
  const _TombolTahun({
    required this.ikon,
    required this.gelap,
    required this.onTap,
  });
  final IconData ikon;
  final bool gelap;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => Material(
        color: gelap ? _kartuGelap : Colors.white,
        shape: CircleBorder(
            side: BorderSide(color: _hijau.withValues(alpha: 0.3))),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
              width: 42, height: 42, child: Icon(ikon, color: _hijau)),
        ),
      );
}

class _Legenda extends StatelessWidget {
  const _Legenda({required this.warna, required this.label});
  final Color warna;
  final String label;
  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircleAvatar(radius: 5, backgroundColor: warna),
          const SizedBox(width: 6),
          Text(label, style: const TextStyle(fontSize: 12)),
        ],
      );
}

/// Grafik batang Sen–Min, batang tumbuh halus saat data berubah.
class TrenBatang extends StatelessWidget {
  const TrenBatang({super.key, required this.data, required this.gelap});
  final List<Transaksi> data;
  final bool gelap;

  @override
  Widget build(BuildContext context) {
    const hari = ['Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'];
    final masuk = List.filled(7, 0);
    final keluar = List.filled(7, 0);
    for (final t in data) {
      final i = t.tanggal.weekday - 1;
      if (t.masuk) {
        masuk[i] += t.jumlah;
      } else {
        keluar[i] += t.jumlah;
      }
    }
    final maks = [...masuk, ...keluar].fold(1, math.max);
    return ValueListenableBuilder<bool>(
      valueListenable: nominalTersembunyi,
      builder: (_, tersembunyi, __) => SizedBox(
      height: 150,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 0; i < 7; i++)
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      // Tersembunyi: batang rata & pudar, tinggi
                      // aslinya tidak membocorkan perbandingan.
                      _batang(tersembunyi ? 0.12 : masuk[i] / maks,
                          tersembunyi
                              ? _hijau.withValues(alpha: 0.25)
                              : _hijau),
                      const SizedBox(width: 3),
                      _batang(tersembunyi ? 0.12 : keluar[i] / maks,
                          tersembunyi
                              ? _oranye.withValues(alpha: 0.25)
                              : _oranye),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(hari[i],
                      style:
                          const TextStyle(fontSize: 11, color: Color(0xFF7FA08E))),
                ],
              ),
            ),
        ],
      ),
      ),
    );
  }

  Widget _batang(double rasio, Color warna) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 850),
      curve: Curves.easeOutCubic,
      width: 11,
      height: 8 + 104 * rasio.clamp(0.0, 1.0),
      decoration: BoxDecoration(
        color: warna,
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(6)),
      ),
    );
  }
}

class ItemTransaksi extends StatelessWidget {
  const ItemTransaksi({super.key, required this.transaksi, this.onTap});
  final Transaksi transaksi;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = transaksi;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        onTap: onTap,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        leading: LingkaranIkonKategori(
            kategori: t.kategori, jenis: t.jenis, ukuran: 50),
        title: Text(t.catatan.isEmpty ? t.kategori : t.catatan,
            style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text('${t.kategori} • ${t.rekening} • ${labelTanggal(t.tanggal)}',
            style: const TextStyle(fontSize: 12)),
        trailing: AngkaAnimasi(
          t.jumlah,
          awalan: t.masuk ? '+ ' : '- ',
          gaya: TextStyle(
            fontWeight: FontWeight.bold,
            color: t.masuk ? _hijau : _merah,
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------- detail per kategori
class DetailKategori extends StatelessWidget {
  const DetailKategori({
    super.key,
    required this.masuk,
    required this.bulan,
    required this.data,
    required this.bukaTransaksi,
  });
  final bool masuk;
  final DateTime bulan;
  final List<Transaksi> data;
  final ValueChanged<Transaksi> bukaTransaksi;

  @override
  Widget build(BuildContext context) {
    final daftar = data.where((t) => t.masuk == masuk).toList();
    final total = daftar.fold(0, (s, t) => s + t.jumlah);
    final perKategori = <String, int>{};
    for (final t in daftar) {
      perKategori[t.kategori] = (perKategori[t.kategori] ?? 0) + t.jumlah;
    }
    final urut = perKategori.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    return Scaffold(
      appBar: AppBar(
        title: Text(masuk ? 'Pemasukan' : 'Pengeluaran'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Center(child: Text(labelBulan(bulan))),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
        children: [
          Muncul(
            indeks: 0,
            child: Container(
              padding: const EdgeInsets.all(22),
              decoration: BoxDecoration(
                gradient: _gradienHijau,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: const Icon(Icons.account_balance_wallet,
                        color: Colors.white, size: 30),
                  ),
                  const SizedBox(width: 16),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(masuk ? 'Total Pemasukan' : 'Total Pengeluaran',
                          style: const TextStyle(color: Colors.white70)),
                      AngkaAnimasi(total,
                          gaya: const TextStyle(
                              color: Colors.white,
                              fontSize: 27,
                              fontWeight: FontWeight.bold)),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 18),
          if (urut.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(child: Text('Belum ada data bulan ini.')),
            )
          else
            for (var i = 0; i < urut.length; i++)
              Muncul(
                indeks: i + 1,
                child: Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 8),
                    leading: LingkaranIkonKategori(
                        kategori: urut[i].key,
                        jenis: masuk ? 'pemasukan' : 'pengeluaran',
                        ukuran: 54),
                    title: Text(urut[i].key,
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: ValueListenableBuilder<bool>(
                      valueListenable: nominalTersembunyi,
                      builder: (_, __, ___) => Text(
                        total == 0
                            ? persenTampil(0, desimal: 1)
                            : persenTampil(
                                urut[i].value / total * 100,
                                desimal: 1),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AngkaAnimasi(urut[i].value,
                            gaya: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: masuk ? _hijau : _merah)),
                        const Icon(Icons.chevron_right, color: Color(0xFF7FA08E)),
                      ],
                    ),
                    onTap: () => Navigator.push(
                      context,
                      ruteHalus(Scaffold(
                        appBar: AppBar(title: Text(urut[i].key)),
                        body: ListView(
                          padding: const EdgeInsets.all(18),
                          children: [
                            for (final t in daftar
                                .where((x) => x.kategori == urut[i].key))
                              ItemTransaksi(
                                  transaksi: t,
                                  onTap: () => bukaTransaksi(t)),
                          ],
                        ),
                      )),
                    ),
                  ),
                ),
              ),
          if (masuk) ...[
            const SizedBox(height: 10),
            Muncul(
              indeks: urut.length + 1,
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surface,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.eco, color: _hijau, size: 34),
                    SizedBox(width: 14),
                    Expanded(
                      child: Text(
                          'Terus pertahankan kebiasaan baik ini! 💚',
                          style: TextStyle(fontWeight: FontWeight.w600)),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- riwayat
class Riwayat extends StatefulWidget {
  const Riwayat({super.key, required this.data, required this.bukaTransaksi});
  final List<Transaksi> data;
  final ValueChanged<Transaksi> bukaTransaksi;
  @override
  State<Riwayat> createState() => _RiwayatState();
}

class _RiwayatState extends State<Riwayat> {
  String _filter = 'Semua';
  String _cari = '';

  @override
  Widget build(BuildContext context) {
    final daftar = widget.data.where((t) {
      if (_filter == 'Pemasukan' && !t.masuk) return false;
      if (_filter == 'Pengeluaran' && t.masuk) return false;
      if (_cari.isNotEmpty &&
          !'${t.kategori} ${t.catatan}'
              .toLowerCase()
              .contains(_cari.toLowerCase())) {
        return false;
      }
      return true;
    }).toList();

    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 110),
        children: [
          const Text('Riwayat',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 14),
          TextField(
            onChanged: (v) => setState(() => _cari = v),
            decoration: InputDecoration(
              hintText: 'Cari kategori atau catatan…',
              prefixIcon: const Icon(Icons.search),
              filled: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              for (final f in ['Semua', 'Pemasukan', 'Pengeluaran'])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 250),
                    child: ChoiceChip(
                      label: Text(f),
                      selected: _filter == f,
                      selectedColor: _hijau,
                      labelStyle: TextStyle(
                          color: _filter == f ? Colors.white : null,
                          fontWeight: FontWeight.w600),
                      onSelected: (_) => setState(() => _filter = f),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 16),
          if (daftar.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(child: Text('Tidak ada transaksi.')),
            )
          else
            for (var i = 0; i < daftar.length; i++)
              Muncul(
                indeks: i.clamp(0, 12),
                child: ItemTransaksi(
                    transaksi: daftar[i],
                    onTap: () => widget.bukaTransaksi(daftar[i])),
              ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- diagram
class Diagram extends StatefulWidget {
  const Diagram({super.key, required this.data});
  final List<Transaksi> data;
  @override
  State<Diagram> createState() => _DiagramState();
}

class _DiagramState extends State<Diagram> {
  String _periode = 'Bulan';

  List<Transaksi> get _terfilter {
    final sekarang = DateTime.now();
    return widget.data.where((t) {
      switch (_periode) {
        case 'Minggu':
          return sekarang.difference(t.tanggal).inDays < 7 &&
              !t.tanggal.isAfter(sekarang);
        case 'Tahun':
          return t.tanggal.year == sekarang.year;
        default:
          return t.tanggal.year == sekarang.year &&
              t.tanggal.month == sekarang.month;
      }
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final data = _terfilter;
    final pemasukan =
        data.where((t) => t.masuk).fold(0, (s, t) => s + t.jumlah);
    final pengeluaran =
        data.where((t) => !t.masuk).fold(0, (s, t) => s + t.jumlah);
    final perKategori = <String, int>{};
    for (final t in data.where((t) => !t.masuk)) {
      perKategori[t.kategori] = (perKategori[t.kategori] ?? 0) + t.jumlah;
    }
    final urut = perKategori.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final maks = math.max(pemasukan, pengeluaran).clamp(1, 1 << 62);

    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 110),
        children: [
          const Text('Diagram Keuangan',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(28),
            ),
            child: Row(
              children: [
                for (final p in ['Minggu', 'Bulan', 'Tahun'])
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setState(() => _periode = p),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 300),
                        curve: Curves.easeOutCubic,
                        padding: const EdgeInsets.symmetric(vertical: 11),
                        decoration: BoxDecoration(
                          color: _periode == p ? _hijau : Colors.transparent,
                          borderRadius: BorderRadius.circular(24),
                        ),
                        child: Text(p,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: _periode == p ? Colors.white : null)),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Muncul(
            indeks: 0,
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: urut.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 36),
                        child: Center(
                            child: Text(
                                'Belum ada pengeluaran pada periode ini.')),
                      )
                    : Row(
                        children: [
                          SizedBox(
                            width: 158,
                            height: 158,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                TweenAnimationBuilder<double>(
                                  key: ValueKey('donut-$_periode-$pengeluaran'),
                                  tween: Tween(begin: 0, end: 1),
                                  duration:
                                      const Duration(milliseconds: 1000),
                                  curve: Curves.easeOutCubic,
                                  builder: (_, v, __) =>
                                      ValueListenableBuilder<bool>(
                                    valueListenable:
                                        nominalTersembunyi,
                                    builder: (_, tersembunyi, __) =>
                                        CustomPaint(
                                      size: const Size(158, 158),
                                      painter: _DonutPainter(
                                          urut, pengeluaran, v,
                                          tersembunyi: tersembunyi),
                                    ),
                                  ),
                                ),
                                Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    AngkaAnimasi(pengeluaran,
                                        gaya: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 16)),
                                    const Text('Total Pengeluaran',
                                        style: TextStyle(
                                            fontSize: 10,
                                            color: Color(0xFF7FA08E))),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 18),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final e in urut)
                                  Padding(
                                    padding:
                                        const EdgeInsets.only(bottom: 10),
                                    child: Row(
                                      children: [
                                        LingkaranIkonKategori(
                                            kategori: e.key,
                                            jenis: 'pengeluaran',
                                            ukuran: 28),
                                        const SizedBox(width: 8),
                                        Expanded(
                                            child: Text(e.key,
                                                style: const TextStyle(
                                                    fontSize: 12))),
                                        ValueListenableBuilder<bool>(
                                          valueListenable:
                                              nominalTersembunyi,
                                          builder: (_, __, ___) => Text(
                                            pengeluaran == 0
                                                ? persenTampil(0,
                                                    desimal: 1)
                                                : persenTampil(
                                                    e.value /
                                                        pengeluaran *
                                                        100,
                                                    desimal: 1),
                                            style: const TextStyle(
                                                fontSize: 12,
                                                fontWeight:
                                                    FontWeight.bold),
                                          ),
                                        ),
                                      ],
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
          if (urut.isNotEmpty) ...[
            const SizedBox(height: 14),
            Muncul(
              indeks: 1,
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surface,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.lightbulb, color: Color(0xFFE9B91E)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ValueListenableBuilder<bool>(
                        valueListenable: nominalTersembunyi,
                        builder: (_, __, ___) => Text(
                          'Pengeluaran terbesar periode ini adalah '
                          '${urut.first.key} '
                          '(${persenTampil(urut.first.value / pengeluaran * 100, desimal: 1)})',
                          style:
                              const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 22),
          const Text('Perbandingan',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          const SizedBox(height: 14),
          Muncul(
            indeks: 2,
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                        child: _kolomBanding(
                            'Pemasukan', pemasukan, pemasukan / maks, _hijau)),
                    const SizedBox(width: 28),
                    Expanded(
                        child: _kolomBanding('Pengeluaran', pengeluaran,
                            pengeluaran / maks, _oranye)),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _kolomBanding(String label, int nilai, double rasio, Color warna) {
    return Column(
      children: [
        AngkaAnimasi(nilai,
            gaya: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        ValueListenableBuilder<bool>(
          valueListenable: nominalTersembunyi,
          builder: (_, tersembunyi, __) => AnimatedContainer(
            duration: const Duration(milliseconds: 900),
            curve: Curves.easeOutCubic,
            width: 44,
            // Tersembunyi: kedua batang sama pendek & pudar.
            height: tersembunyi
                ? 26
                : 14 + 110 * rasio.clamp(0.0, 1.0),
            decoration: BoxDecoration(
              color: tersembunyi
                  ? warna.withValues(alpha: 0.25)
                  : warna,
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(label, style: const TextStyle(color: Color(0xFF7FA08E))),
      ],
    );
  }
}

class _DonutPainter extends CustomPainter {
  _DonutPainter(this.urut, this.total, this.progres,
      {this.tersembunyi = false});
  final List<MapEntry<String, int>> urut;
  final int total;
  final double progres;
  final bool tersembunyi;

  @override
  void paint(Canvas canvas, Size size) {
    if (total <= 0) return;
    final rect = Offset.zero & size;
    var mulai = -math.pi / 2;
    final cat = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 26
      ..strokeCap = StrokeCap.butt;
    if (tersembunyi) {
      // Cincin abu polos: proporsi kategori tidak terbaca.
      cat.color = const Color(0xFF7FA08E).withValues(alpha: 0.35);
      canvas.drawArc(
          rect.deflate(14), mulai, math.pi * 2 * progres, false, cat);
      return;
    }
    for (final e in urut) {
      final sapuan = (e.value / total) * math.pi * 2 * progres;
      cat.color = warnaKategori(e.key);
      canvas.drawArc(rect.deflate(14), mulai, sapuan, false, cat);
      mulai += (e.value / total) * math.pi * 2;
    }
  }

  @override
  bool shouldRepaint(_DonutPainter lama) =>
      lama.progres != progres ||
      lama.total != total ||
      lama.tersembunyi != tersembunyi;
}


// ------------------------------------------------------------- foto profil
/// Batas hasil kompres: cukup tajam untuk avatar, tetap ringan
/// untuk SQLite/Firestore (base64 sekitar <=200 ribu karakter).
const _maksByteFotoProfil = 150 * 1024;

Uint8List? decodeFotoProfil(String base64) {
  if (base64.isEmpty || base64.length > 220000) return null;
  try {
    final bytes = base64Decode(base64);
    return bytes.length <= _maksByteFotoProfil ? bytes : null;
  } catch (_) {
    return null;
  }
}

/// Potong tengah jadi persegi lalu kecilkan bertahap sampai ringan.
/// Memakai decoder bawaan Flutter, tanpa paket/dependensi baru.
Future<Uint8List?> kompresFotoProfil(Uint8List sumber) async {
  final codec = await ui.instantiateImageCodec(sumber);
  final frame = await codec.getNextFrame();
  final gambar = frame.image;
  try {
    final sisiSumber = math.min(gambar.width, gambar.height).toDouble();
    final sumberRect = Rect.fromLTWH(
      (gambar.width - sisiSumber) / 2,
      (gambar.height - sisiSumber) / 2,
      sisiSumber,
      sisiSumber,
    );
    for (final sisi in [320, 256, 224, 192, 160, 128]) {
      final perekam = ui.PictureRecorder();
      final kanvas = Canvas(perekam);
      kanvas.drawImageRect(
        gambar,
        sumberRect,
        Rect.fromLTWH(0, 0, sisi.toDouble(), sisi.toDouble()),
        Paint()..filterQuality = FilterQuality.high,
      );
      final hasilGambar =
          await perekam.endRecording().toImage(sisi, sisi);
      final data =
          await hasilGambar.toByteData(format: ui.ImageByteFormat.png);
      hasilGambar.dispose();
      final bytes = data?.buffer.asUint8List();
      if (bytes != null && bytes.length <= _maksByteFotoProfil) {
        return bytes;
      }
    }
    return null;
  } finally {
    gambar.dispose();
    codec.dispose();
  }
}

class AvatarProfil extends StatelessWidget {
  const AvatarProfil({
    super.key,
    required this.bytes,
    required this.radius,
    this.onTap,
    this.tampilBadgeKamera = false,
  });
  final Uint8List? bytes;
  final double radius;
  final VoidCallback? onTap;
  final bool tampilBadgeKamera;

  @override
  Widget build(BuildContext context) {
    final avatar = Container(
      width: radius * 2,
      height: radius * 2,
      decoration: const BoxDecoration(
          gradient: _gradienHijau, shape: BoxShape.circle),
      clipBehavior: Clip.antiAlias,
      child: bytes == null
          ? Icon(Icons.account_balance_wallet,
              color: Colors.white, size: radius * 1.08)
          : Image.memory(
              bytes!,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => Icon(
                  Icons.account_balance_wallet,
                  color: Colors.white,
                  size: radius * 1.08),
            ),
    );
    final isi = tampilBadgeKamera
        ? Stack(
            clipBehavior: Clip.none,
            children: [
              avatar,
              Positioned(
                right: -2,
                bottom: -2,
                child: Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(
                    color: _hijau,
                    shape: BoxShape.circle,
                    border: Border.all(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        width: 2),
                  ),
                  child: const Icon(Icons.photo_camera,
                      color: Colors.white, size: 15),
                ),
              ),
            ],
          )
        : avatar;
    return Semantics(
      button: onTap != null,
      label: bytes == null ? 'Tambah foto profil' : 'Foto profil',
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: isi,
      ),
    );
  }
}

// ---------------------------------------------------------------- pengaturan
class Pengaturan extends StatelessWidget {
  const Pengaturan({
    super.key,
    required this.gelap,
    required this.ubahGelap,
    required this.notifikasi,
    required this.ubahNotifikasi,
    required this.jamPengingat,
    required this.ubahJamPengingat,
    required this.tersembunyi,
    required this.ubahTersembunyi,
    required this.notifAnggaran,
    required this.ubahNotifAnggaran,
    required this.anggaran,
    required this.ubahAnggaran,
    required this.data,
    required this.keluar,
    required this.fotoProfil,
    required this.ubahFotoProfil,
    required this.muatUlang,
    required this.bacaNotif,
    required this.izinNotif,
    required this.jumlahDrafNotif,
    required this.ubahBacaNotif,
    required this.bukaKonfirmasiNotif,
  });
  final bool gelap;
  final ValueChanged<bool> ubahGelap;
  final bool notifikasi;
  final Future<void> Function(bool) ubahNotifikasi;
  final TimeOfDay jamPengingat;
  final Future<void> Function(TimeOfDay) ubahJamPengingat;
  final bool tersembunyi;
  final ValueChanged<bool> ubahTersembunyi;
  final bool notifAnggaran;
  final Future<void> Function(bool) ubahNotifAnggaran;
  final int anggaran;
  final Future<void> Function(int) ubahAnggaran;
  final List<Transaksi> data;
  final VoidCallback keluar;
  final Uint8List? fotoProfil;
  final Future<void> Function(Uint8List?) ubahFotoProfil;
  final Future<void> Function() muatUlang;
  final bool bacaNotif;
  final bool izinNotif;
  final int jumlahDrafNotif;
  final Future<void> Function(bool) ubahBacaNotif;
  final VoidCallback bukaKonfirmasiNotif;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 110),
        children: [
          const Text('Pengaturan',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 18),
          Muncul(
            indeks: 0,
            child: Row(
              children: [
                AvatarProfil(
                  bytes: fotoProfil,
                  radius: 32,
                  tampilBadgeKamera: true,
                  onTap: () => _pilihFotoProfil(context),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          Cloud.pengguna?.displayName ??
                              'Green Wallet',
                          style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.bold)),
                      Text(
                          Cloud.pengguna?.email ??
                              'Mode tamu — data hanya di HP ini',
                          style:
                              const TextStyle(color: Color(0xFF7FA08E))),
                      Text(Cloud.status,
                          style: const TextStyle(
                              color: Color(0xFF7FA08E), fontSize: 12)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          Muncul(
            indeks: 1,
            child: Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.account_circle, color: _hijau),
                    title: const Text('Foto Profil'),
                    subtitle: Text(fotoProfil == null
                        ? 'Tambah foto sendiri'
                        : 'Ganti atau hapus foto'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _pilihFotoProfil(context),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.track_changes, color: _merah),
                    title: const Text('Atur Anggaran Bulanan'),
                    subtitle: ValueListenableBuilder<bool>(
                      valueListenable: nominalTersembunyi,
                      builder: (_, __, ___) => Text(anggaran > 0
                          ? rpTampil(anggaran)
                          : 'Belum diatur'),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _dialogAnggaran(context),
                  ),
                  const Divider(height: 1, indent: 56),
                  SwitchListTile(
                    secondary: Icon(
                        tersembunyi
                            ? Icons.visibility_off_rounded
                            : Icons.visibility_rounded,
                        color: _hijau),
                    title: const Text('Sembunyikan Nominal'),
                    subtitle: Text(tersembunyi
                        ? 'Saldo & transaksi tampil Rp \u2022\u2022\u2022\u2022'
                        : 'Nominal tampil seperti biasa'),
                    value: tersembunyi,
                    activeThumbColor: _hijau,
                    onChanged: ubahTersembunyi,
                  ),
                  const Divider(height: 1, indent: 56),
                  SwitchListTile(
                    secondary:
                        const Icon(Icons.dark_mode, color: Color(0xFF5B8DEF)),
                    title: const Text('Mode Gelap'),
                    value: gelap,
                    activeThumbColor: _hijau,
                    onChanged: ubahGelap,
                  ),
                  const Divider(height: 1, indent: 56),
                  SwitchListTile(
                    secondary: const Icon(Icons.notifications,
                        color: Color(0xFFF39A18)),
                    title: const Text('Pengingat Harian'),
                    subtitle: Text(notifikasi
                        ? 'Setiap hari ${jamPengingat.format(context)} '
                            '— catat pengeluaran'
                        : 'Mati'),
                    value: notifikasi,
                    activeThumbColor: _hijau,
                    onChanged: (v) => ubahNotifikasi(v),
                  ),
                  if (notifikasi) ...[
                    ListTile(
                      leading: const Icon(Icons.schedule,
                          color: Color(0xFFF39A18)),
                      title: const Text('Jam Pengingat'),
                      subtitle: Text(jamPengingat.format(context)),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () async {
                        final dipilih = await showTimePicker(
                          context: context,
                          initialTime: jamPengingat,
                          helpText: 'Jam pengingat harian',
                        );
                        if (dipilih != null) {
                          await ubahJamPengingat(dipilih);
                        }
                      },
                    ),
                    SwitchListTile(
                      secondary: const Icon(Icons.warning_amber,
                          color: Color(0xFFE9B91E)),
                      title: const Text('Peringatan Anggaran'),
                      subtitle: const Text(
                          'Ingatkan pukul 08.00 bila anggaran '
                          'bulan ini sudah 80% terpakai'),
                      value: notifAnggaran,
                      activeThumbColor: _hijau,
                      onChanged: (v) => ubahNotifAnggaran(v),
                    ),
                    ListTile(
                      leading: const Icon(Icons.notifications_active,
                          color: _hijau),
                      title: const Text('Uji Notifikasi'),
                      subtitle: const Text(
                          'Kirim notifikasi contoh sekarang'),
                      onTap: () async {
                        final ok = await Pengingat.tes();
                        if (context.mounted) {
                          ScaffoldMessenger.of(context)
                              .showSnackBar(SnackBar(
                                  content: Text(ok
                                      ? 'Notifikasi tes terkirim, '
                                          'cek bilah notifikasi HP.'
                                      : 'Izin notifikasi ditolak. '
                                          'Aktifkan di Pengaturan HP > '
                                          'Aplikasi > Green Wallet > '
                                          'Notifikasi.')));
                        }
                      },
                    ),
                  ],
                  const Divider(height: 1, indent: 56),
                  SwitchListTile(
                    secondary: const Icon(Icons.mark_email_unread,
                        color: Color(0xFF14B8A6)),
                    title: const Text('Deteksi dari Notifikasi'),
                    subtitle: Text(!bacaNotif
                        ? 'Baca notifikasi bank/dompet digital, konfirmasi '
                            'manual sebelum simpan'
                        : izinNotif
                            ? 'Aktif — hanya aplikasi bank/dompet digital, '
                                'tersimpan lokal'
                            : 'Izin akses notifikasi belum aktif '
                                'di Pengaturan HP'),
                    value: bacaNotif,
                    activeThumbColor: _hijau,
                    onChanged: (v) => ubahBacaNotif(v),
                  ),
                  if (bacaNotif && !izinNotif)
                    ListTile(
                      leading: const Icon(Icons.settings_applications,
                          color: Color(0xFF14B8A6)),
                      title: const Text('Aktifkan Akses Notifikasi'),
                      subtitle: const Text(
                          'Buka Pengaturan HP, nyalakan Green Wallet'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => BacaNotif.bukaPengaturanAkses(),
                    ),
                  if (jumlahDrafNotif > 0)
                    ListTile(
                      leading: const Icon(Icons.fact_check,
                          color: _hijau),
                      title: Text(
                          '$jumlahDrafNotif transaksi menunggu '
                          'konfirmasi'),
                      subtitle: const Text(
                          'Periksa nominalnya, belum tersimpan'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: bukaKonfirmasiNotif,
                    ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.savings, color: _hijau),
                    title: const Text('Target Tabungan'),
                    subtitle: const Text('Target, terkumpul, dan progres'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.push(
                        context, ruteHalus(const HalamanTarget())),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.account_balance_wallet,
                        color: Color(0xFF399BE5)),
                    title: const Text('Rekening'),
                    subtitle: const Text('Multi rekening dan saldonya'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Navigator.push(
                          context,
                          ruteHalus(HalamanRekening(
                              data: data, muatUlang: muatUlang)));
                      await muatUlang();
                    },
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.handshake,
                        color: Color(0xFFF39A18)),
                    title: const Text('Hutang & Piutang'),
                    subtitle: const Text('Catatan, jatuh tempo, dan lunas'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.push(
                        context, ruteHalus(const HalamanHutang())),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.lock, color: _hijau),
                    title: const Text('Keamanan'),
                    subtitle: const Text('Kunci PIN dan biometrik'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.push(
                        context, ruteHalus(const HalamanKeamanan())),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.description,
                        color: Color(0xFF399BE5)),
                    title: const Text('Ekspor Laporan'),
                    subtitle: const Text('CSV, PDF, atau Excel'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _pilihEkspor(context),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.cloud_sync,
                        color: Color(0xFF25B985)),
                    title: const Text('Sinkronkan Sekarang'),
                    subtitle: Text(Cloud.pengguna == null
                        ? 'Masuk dulu supaya catatan tersimpan di akun'
                        : Cloud.status),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Cloud.sinkronkan();
                      await muatUlang();
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(Cloud.status)));
                      }
                    },
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.cloud_upload,
                        color: Color(0xFF25B985)),
                    title: const Text('Cadangan Data'),
                    subtitle: const Text('Salinan data lokal'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _backup(context),
                  ),
                  const Divider(height: 1, indent: 56),
                  ListTile(
                    leading: const Icon(Icons.info, color: Color(0xFF7FA08E)),
                    title: const Text('Tentang Aplikasi'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showAboutDialog(
                      context: context,
                      applicationName: 'Green Wallet',
                      applicationVersion: '1.2.0',
                      applicationIcon: const Icon(
                          Icons.account_balance_wallet,
                          color: _hijau,
                          size: 44),
                      children: const [
                        Text('Catatan keuangan harian lebih mudah & '
                            'terorganisir. Masuk Google menyimpan catatan '
                            'di akunmu dan tetap bisa tanpa internet; '
                            'pindai struk dibaca otomatis di perangkat.'),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 22),
          Muncul(
            indeks: 2,
            child: FilledButton(
              onPressed: keluar,
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.surface,
                foregroundColor: _hijau,
                padding: const EdgeInsets.symmetric(vertical: 16),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18)),
              ),
              child: Text(Cloud.pengguna == null ? 'Keluar' : 'Keluar dari Akun',
                  style:
                      TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }


  Future<void> _pilihFotoProfil(BuildContext context) async {
    final aksi = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library, color: _hijau),
              title: Text(fotoProfil == null
                  ? 'Pilih dari Galeri'
                  : 'Ganti dari Galeri'),
              onTap: () => Navigator.pop(ctx, 'galeri'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera, color: _hijau),
              title: const Text('Ambil dari Kamera'),
              onTap: () => Navigator.pop(ctx, 'kamera'),
            ),
            if (fotoProfil != null)
              ListTile(
                leading: const Icon(Icons.delete, color: _merah),
                title: const Text('Hapus Foto Profil'),
                onTap: () => Navigator.pop(ctx, 'hapus'),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (aksi == null || !context.mounted) return;
    if (aksi == 'hapus') {
      final yakin = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Hapus foto profil?'),
          content: Text(Cloud.pengguna == null
              ? 'Foto akan dihapus dari HP ini.'
              : 'Foto akan dihapus dari HP dan akun kamu.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Batal')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Hapus')),
          ],
        ),
      );
      if (yakin != true || !context.mounted) return;
      await ubahFotoProfil(null);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Foto profil dihapus.')));
      }
      return;
    }
    try {
      final berkas = await ImagePicker().pickImage(
        source: aksi == 'kamera' ? ImageSource.camera : ImageSource.gallery,
        maxWidth: 1024,
        maxHeight: 1024,
        imageQuality: 82,
      );
      if (berkas == null || !context.mounted) return;
      final mentah = await berkas.readAsBytes();
      final kecil = await kompresFotoProfil(mentah);
      if (!context.mounted) return;
      if (kecil == null) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Foto terlalu besar/rumit, coba foto lain.')));
        return;
      }
      await ubahFotoProfil(kecil);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(Cloud.pengguna == null
                ? 'Foto profil tersimpan di HP ini.'
                : 'Foto profil tersimpan, sinkron ke akun berjalan.')));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text(
                'Foto gagal dibuka. Cek izin galeri/kamera lalu coba lagi.')));
      }
    }
  }

  Future<void> _dialogAnggaran(BuildContext context) async {
    final kontrol = TextEditingController(
        text: anggaran > 0 ? formatNominalSen(anggaran) : '');
    final hasil = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Anggaran Bulanan'),
        content: TextField(
          controller: kontrol,
          keyboardType:
              const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: const [FormatNominalIndonesia()],
          decoration: const InputDecoration(
              prefixText: 'Rp ',
              labelText: 'Batas pengeluaran / bulan',
              helperText: 'Titik ribuan & koma desimal otomatis'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Batal')),
          FilledButton(
            onPressed: () =>
                Navigator.pop(ctx, parseNominalSen(kontrol.text) ?? 0),
            child: const Text('Simpan'),
          ),
        ],
      ),
    );
    if (hasil != null) ubahAnggaran(hasil);
  }

  Future<void> _ekspor(BuildContext context) async {
    final baris = StringBuffer('Tanggal,Jenis,Kategori,Rekening,Catatan,Jumlah\n');
    for (final t in data.reversed) {
      baris.writeln(
          '${t.tanggal.toIso8601String().substring(0, 10)},${t.jenis},'
          '"${t.kategori}","${_amanCsv(t.rekening)}","${_amanCsv(t.catatan)}",'
          '${t.jumlah ~/ 100}.${(t.jumlah % 100).toString().padLeft(2, '0')}');
    }
    final dir = await getApplicationDocumentsDirectory();
    final berkas = File('${dir.path}/laporan-green-wallet.csv');
    await berkas.writeAsString(baris.toString());
    await Clipboard.setData(ClipboardData(text: baris.toString()));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Laporan tersalin & tersimpan: ${berkas.path}')));
  }

  Future<void> _pilihEkspor(BuildContext context) async {
    final format = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.table_chart, color: _hijau),
            title: const Text('Ekspor CSV'),
            subtitle: const Text('Tersalin dan tersimpan sebagai berkas'),
            onTap: () => Navigator.pop(ctx, 'csv'),
          ),
          ListTile(
            leading: const Icon(Icons.picture_as_pdf, color: _merah),
            title: const Text('Ekspor PDF'),
            subtitle: const Text('Laporan siap cetak/bagikan'),
            onTap: () => Navigator.pop(ctx, 'pdf'),
          ),
          ListTile(
            leading: const Icon(Icons.grid_on, color: _hijau),
            title: const Text('Ekspor Excel'),
            subtitle: const Text('Berkas .xlsx untuk Excel/Sheets'),
            onTap: () => Navigator.pop(ctx, 'excel'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (format == null || !context.mounted) return;
    if (format == 'csv') {
      await _ekspor(context);
      return;
    }
    try {
      final berkas = format == 'pdf'
          ? await EksporBerkas.pdf(data)
          : await EksporBerkas.excel(data);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(
                'Laporan ${format == 'pdf' ? 'PDF' : 'Excel'} tersimpan: '
                '${berkas.path}')));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Ekspor gagal, coba lagi.')));
      }
    }
  }

  String _amanCsv(String s) {
    final bersih = s.replaceAll('"', '""');
    // Cegah formula injection saat CSV dibuka di spreadsheet.
    return RegExp(r'^[=+@\t\r-]').hasMatch(bersih)
        ? "'$bersih"
        : bersih;
  }

  Future<void> _backup(BuildContext context) async {
    final dir = await getApplicationDocumentsDirectory();
    final sumber = File('${dir.path}/green_wallet.db');
    final cap = DateTime.now()
        .toIso8601String()
        .replaceAll(RegExp(r'[^0-9]'), '')
        .substring(0, 14);
    final tujuan = File('${dir.path}/backup-green-wallet-$cap.db');
    await sumber.copy(tujuan.path);
    // Cadangan JSON yang mudah dibaca: transaksi + target +
    // rekening + hutang-piutang. PIN tidak ikut dicadangkan.
    final json = File('${dir.path}/cadangan-green-wallet-$cap.json');
    await json.writeAsString(jsonEncode({
      'dibuat': DateTime.now().toIso8601String(),
      'transaksi': data
          .map((t) => {
                'jenis': t.jenis,
                'jumlah_sen': t.jumlah,
                'kategori': t.kategori,
                'rekening': t.rekening,
                'catatan': t.catatan,
                'tanggal': t.tanggal.toIso8601String().substring(0, 10),
              })
          .toList(),
      'target_tabungan': (await FiturData.target(mentah: true))
          .map((e) => e.toJson())
          .toList(),
      'rekening': (await FiturData.rekening(mentah: true))
          .map((e) => e.toJson())
          .toList(),
      'hutang_piutang': (await FiturData.hutang(mentah: true))
          .map((e) => e.toJson())
          .toList(),
    }));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Cadangan tersimpan: ${tujuan.path} dan ${json.path}')));
  }
}


// ------------------------------------------------ fitur tambahan
/// Target tabungan, multi rekening, dan hutang-piutang disimpan
/// sebagai daftar JSON di tabel pengaturan (kunci fitur_*_json)
/// dan ikut tersinkron per akun lewat dokumen pengaturan cloud.
/// Tiap item punya id + diubah_pada + terhapus (tombstone), jadi
/// gabungan dua perangkat memilih versi item yang lebih baru,
/// bukan menimpa seluruh daftar. Batas jumlah item menjaga
/// dokumen cloud tetap kecil.
String _idFitur() =>
    '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}'
    '${math.Random.secure().nextInt(1 << 30).toRadixString(36)}';

int _senAman(Object? v) {
  final n = v is num ? v.toInt() : int.tryParse('$v') ?? 0;
  return n.clamp(0, _maksSen);
}

String _teksAman(Object? v, int maks) {
  final t = '${v ?? ''}'.trim();
  return t.length > maks ? t.substring(0, maks) : t;
}

class TargetTabungan {
  TargetTabungan({
    required this.id,
    required this.nama,
    required this.target,
    this.terkumpul = 0,
    this.tanggalTarget,
    this.diubahPada = 0,
    this.terhapus = false,
  });
  final String id;
  String nama;
  int target; // sen
  int terkumpul; // sen
  DateTime? tanggalTarget;
  int diubahPada;
  bool terhapus;
  double get persen =>
      target <= 0 ? 0 : (terkumpul / target).clamp(0.0, 1.0);
  Map<String, Object?> toJson() => {
        'id': id,
        'nama': nama,
        'target': target,
        'terkumpul': terkumpul,
        'tanggal_target': tanggalTarget?.toIso8601String().substring(0, 10),
        'diubah_pada': diubahPada,
        'terhapus': terhapus,
      };
  static TargetTabungan? dariJson(Map<String, dynamic> m) {
    final nama = _teksAman(m['nama'], 60);
    if (nama.isEmpty || m['id'] is! String) return null;
    return TargetTabungan(
      id: m['id'] as String,
      nama: nama,
      target: _senAman(m['target']),
      terkumpul: _senAman(m['terkumpul']),
      tanggalTarget: DateTime.tryParse('${m['tanggal_target'] ?? ''}'),
      diubahPada: (m['diubah_pada'] as num?)?.toInt() ?? 0,
      terhapus: m['terhapus'] == true,
    );
  }
}

class Rekening {
  Rekening({
    required this.id,
    required this.nama,
    required this.jenis,
    this.saldoAwal = 0,
    this.diubahPada = 0,
    this.terhapus = false,
  });
  final String id;
  String nama;
  String jenis; // Tunai | Bank | Dompet Digital | Lainnya
  int saldoAwal; // sen, boleh negatif tidak dipakai: minimal 0
  int diubahPada;
  bool terhapus;
  Map<String, Object?> toJson() => {
        'id': id,
        'nama': nama,
        'jenis': jenis,
        'saldo_awal': saldoAwal,
        'diubah_pada': diubahPada,
        'terhapus': terhapus,
      };
  static Rekening? dariJson(Map<String, dynamic> m) {
    final nama = _teksAman(m['nama'], 40);
    if (nama.isEmpty || m['id'] is! String) return null;
    const jenisValid = {'Tunai', 'Bank', 'Dompet Digital', 'Lainnya'};
    return Rekening(
      id: m['id'] as String,
      nama: nama,
      jenis: jenisValid.contains(m['jenis']) ? m['jenis'] as String : 'Lainnya',
      saldoAwal: _senAman(m['saldo_awal']),
      diubahPada: (m['diubah_pada'] as num?)?.toInt() ?? 0,
      terhapus: m['terhapus'] == true,
    );
  }
}

class HutangPiutang {
  HutangPiutang({
    required this.id,
    required this.jenis,
    required this.nama,
    required this.jumlah,
    this.jatuhTempo,
    this.lunas = false,
    this.catatan = '',
    this.diubahPada = 0,
    this.terhapus = false,
  });
  final String id;
  String jenis; // hutang (saya berhutang) | piutang (orang berhutang ke saya)
  String nama;
  int jumlah; // sen
  DateTime? jatuhTempo;
  bool lunas;
  String catatan;
  int diubahPada;
  bool terhapus;
  bool get lewatTempo =>
      !lunas &&
      jatuhTempo != null &&
      jatuhTempo!.isBefore(DateTime(
          DateTime.now().year, DateTime.now().month, DateTime.now().day));
  Map<String, Object?> toJson() => {
        'id': id,
        'jenis': jenis,
        'nama': nama,
        'jumlah': jumlah,
        'jatuh_tempo': jatuhTempo?.toIso8601String().substring(0, 10),
        'lunas': lunas,
        'catatan': catatan,
        'diubah_pada': diubahPada,
        'terhapus': terhapus,
      };
  static HutangPiutang? dariJson(Map<String, dynamic> m) {
    final nama = _teksAman(m['nama'], 60);
    if (nama.isEmpty || m['id'] is! String) return null;
    return HutangPiutang(
      id: m['id'] as String,
      jenis: m['jenis'] == 'piutang' ? 'piutang' : 'hutang',
      nama: nama,
      jumlah: _senAman(m['jumlah']),
      jatuhTempo: DateTime.tryParse('${m['jatuh_tempo'] ?? ''}'),
      lunas: m['lunas'] == true,
      catatan: _teksAman(m['catatan'], 200),
      diubahPada: (m['diubah_pada'] as num?)?.toInt() ?? 0,
      terhapus: m['terhapus'] == true,
    );
  }
}

class FiturData {
  static const kunciTarget = 'fitur_target_json';
  static const kunciRekening = 'fitur_rekening_json';
  static const kunciHutang = 'fitur_hutang_json';
  static const semuaKunci = [kunciTarget, kunciRekening, kunciHutang];

  static List<Map<String, dynamic>> _daftarMentah(String? teks) {
    if (teks == null || teks.isEmpty) return [];
    try {
      final hasil = jsonDecode(teks);
      if (hasil is! List) return [];
      return hasil
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .take(200)
          .toList();
    } catch (_) {
      return []; // JSON rusak tidak mematikan aplikasi
    }
  }

  static Future<List<TargetTabungan>> target({bool mentah = false}) async {
    final daftar = _daftarMentah(await Db.ambilPengaturan(kunciTarget))
        .map(TargetTabungan.dariJson)
        .whereType<TargetTabungan>()
        .toList();
    return mentah ? daftar : daftar.where((e) => !e.terhapus).toList();
  }

  static Future<List<Rekening>> rekening({bool mentah = false}) async {
    var daftar = _daftarMentah(await Db.ambilPengaturan(kunciRekening))
        .map(Rekening.dariJson)
        .whereType<Rekening>()
        .toList();
    if (!mentah) daftar = daftar.where((e) => !e.terhapus).toList();
    if (daftar.isEmpty && !mentah) {
      daftar = [Rekening(id: 'utama', nama: 'Utama', jenis: 'Tunai')];
    }
    return daftar;
  }

  static Future<List<HutangPiutang>> hutang({bool mentah = false}) async {
    final daftar = _daftarMentah(await Db.ambilPengaturan(kunciHutang))
        .map(HutangPiutang.dariJson)
        .whereType<HutangPiutang>()
        .toList();
    return mentah ? daftar : daftar.where((e) => !e.terhapus).toList();
  }

  static Future<void> _simpanDaftar(
      String kunci, List<Map<String, Object?>> daftar) async {
    await Db.simpanPengaturan(kunci, jsonEncode(daftar));
  }

  static Future<void> simpanTarget(List<TargetTabungan> daftar) =>
      _simpanDaftar(kunciTarget, daftar.map((e) => e.toJson()).toList());
  static Future<void> simpanRekening(List<Rekening> daftar) =>
      _simpanDaftar(kunciRekening, daftar.map((e) => e.toJson()).toList());
  static Future<void> simpanHutang(List<HutangPiutang> daftar) =>
      _simpanDaftar(kunciHutang, daftar.map((e) => e.toJson()).toList());

  /// Gabung daftar lokal + cloud per item: diubah_pada lebih baru
  /// menang, tombstone ikut supaya hapus tidak hidup lagi.
  static Future<void> gabungDariCloud(String kunci, String teksCloud) async {
    final lokal = _daftarMentah(await Db.ambilPengaturan(kunci));
    final perId = <String, Map<String, dynamic>>{};
    for (final m in [...lokal, ..._daftarMentah(teksCloud)]) {
      final id = m['id'];
      if (id is! String || id.isEmpty) continue;
      final lama = perId[id];
      final capBaru = (m['diubah_pada'] as num?)?.toInt() ?? 0;
      final capLama = (lama?['diubah_pada'] as num?)?.toInt() ?? -1;
      if (lama == null || capBaru >= capLama) perId[id] = m;
    }
    final gabungan = perId.values.take(200).toList();
    await Db.simpanPengaturan(kunci, jsonEncode(gabungan), keCloud: false);
  }

  /// Saldo rekening = saldo awal + pemasukan - pengeluaran
  /// transaksi yang memakai nama rekening itu.
  static int saldoRekening(Rekening r, List<Transaksi> data) {
    var saldo = r.saldoAwal;
    for (final t in data) {
      if (t.rekening != r.nama) continue;
      saldo += t.masuk ? t.jumlah : -t.jumlah;
    }
    return saldo;
  }
}

/// Kunci PIN + biometrik. PIN tidak pernah disimpan apa adanya:
/// yang disimpan hanya garam acak + hash SHA-256 berulang, dan
/// hanya di HP ini (tidak ikut cloud). Lupa PIN = tidak ada jalan
/// pintas; pengguna diperingatkan saat menyalakan fitur.
class KunciAplikasi {
  static final _biometrik = LocalAuthentication();

  static Future<bool> pinAktif() async =>
      await Db.ambilPengaturan('pin_aktif') == '1' &&
      (await Db.ambilPengaturan('pin_hash') ?? '').isNotEmpty;

  static Future<bool> biometrikAktif() async =>
      await Db.ambilPengaturan('biometrik_aktif') == '1';

  static String _hash(String garam, String pin) {
    var nilai = '$garam:$pin';
    for (var i = 0; i < 10000; i++) {
      nilai = sha256.convert(utf8.encode(nilai)).toString();
    }
    return nilai;
  }

  static Future<void> aturPin(String pin) async {
    final acak = math.Random.secure();
    final garam = List.generate(
            16, (_) => acak.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
    await Db.simpanPengaturan('pin_garam', garam, keCloud: false);
    await Db.simpanPengaturan('pin_hash', _hash(garam, pin),
        keCloud: false);
    await Db.simpanPengaturan('pin_aktif', '1', keCloud: false);
  }

  static Future<bool> cocok(String pin) async {
    final garam = await Db.ambilPengaturan('pin_garam') ?? '';
    final hash = await Db.ambilPengaturan('pin_hash') ?? '';
    if (garam.isEmpty || hash.isEmpty) return false;
    return _hash(garam, pin) == hash;
  }

  static Future<void> matikan() async {
    await Db.simpanPengaturan('pin_aktif', '0', keCloud: false);
    await Db.simpanPengaturan('pin_hash', '', keCloud: false);
    await Db.simpanPengaturan('pin_garam', '', keCloud: false);
    await Db.simpanPengaturan('biometrik_aktif', '0', keCloud: false);
  }

  static Future<bool> perangkatDukungBiometrik() async {
    try {
      return await _biometrik.isDeviceSupported() &&
          await _biometrik.canCheckBiometrics;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> autentikasiBiometrik() async {
    try {
      return await _biometrik.authenticate(
        localizedReason: 'Buka Green Wallet',
        options: const AuthenticationOptions(
          biometricOnly: true,
          stickyAuth: true,
        ),
      );
    } catch (_) {
      return false;
    }
  }
}

/// Ekspor PDF dan Excel dibuat langsung di perangkat tanpa paket
/// tambahan: PDF teks sederhana multi-halaman dan berkas .xlsx
/// (zip berisi XML lembar kerja) yang bisa dibuka Excel/Sheets.
class EksporBerkas {
  static String _cap() => DateTime.now()
      .toIso8601String()
      .replaceAll(RegExp(r'[^0-9]'), '')
      .substring(0, 14);

  static Future<File> pdf(List<Transaksi> data) async {
    final urut = [...data]..sort((a, b) => a.tanggal.compareTo(b.tanggal));
    final masuk =
        urut.where((t) => t.masuk).fold(0, (s, t) => s + t.jumlah);
    final keluar =
        urut.where((t) => !t.masuk).fold(0, (s, t) => s + t.jumlah);
    final baris = <String>[
      'LAPORAN GREEN WALLET',
      'Dibuat ${labelTanggal(DateTime.now())}',
      'Total pemasukan: ${rp(masuk)}',
      'Total pengeluaran: ${rp(keluar)}',
      'Saldo: ${rp(masuk - keluar)}',
      '',
      'Tanggal | Jenis | Kategori | Rekening | Catatan | Jumlah',
    ];
    for (final t in urut) {
      baris.add('${labelTanggal(t.tanggal)} | '
          '${t.masuk ? 'Pemasukan' : 'Pengeluaran'} | ${t.kategori} | '
          '${t.rekening} | ${t.catatan} | '
          '${t.masuk ? '+' : '-'}${rp(t.jumlah)}');
    }
    if (urut.isEmpty) baris.add('Belum ada transaksi.');
    final dir = await getApplicationDocumentsDirectory();
    final berkas = File('${dir.path}/laporan-green-wallet-${_cap()}.pdf');
    await berkas.writeAsBytes(_buatPdf(baris));
    return berkas;
  }

  static String _amanPdf(String s) => s
      .replaceAll('\\', r'\\')
      .replaceAll('(', r'\(')
      .replaceAll(')', r'\)')
      .replaceAll(RegExp(r'[^\x20-\x7E]'), '-');

  static List<int> _buatPdf(List<String> baris) {
    const perHalaman = 42;
    final halaman = <List<String>>[];
    for (var i = 0; i < baris.length; i += perHalaman) {
      halaman.add(baris.sublist(
          i, math.min(i + perHalaman, baris.length)));
    }
    if (halaman.isEmpty) halaman.add(const []);
    // Objek: 1 katalog, 2 halaman, 3 font, lalu isi+halaman bergantian.
    final objek = <String>[];
    final anakHalaman = <int>[];
    for (var i = 0; i < halaman.length; i++) {
      anakHalaman.add(5 + i * 2);
    }
    objek.add('<< /Type /Catalog /Pages 2 0 R >>');
    objek.add('<< /Type /Pages /Kids '
        '[${anakHalaman.map((n) => '$n 0 R').join(' ')}] '
        '/Count ${halaman.length} >>');
    objek.add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
    objek.add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>');
    for (var i = 0; i < halaman.length; i++) {
      final isi = StringBuffer();
      var y = 800;
      for (var j = 0; j < halaman[i].length; j++) {
        final teks = halaman[i][j];
        final judul = i == 0 && j == 0;
        isi.writeln('BT /F${judul ? 2 : 1} ${judul ? 16 : 10} Tf '
            '40 $y Td (${_amanPdf(teks)}) Tj ET');
        y -= judul ? 26 : 16;
      }
      final aliran = isi.toString();
      objek.add('<< /Length ${aliran.length} >>\nstream\n$aliran'
          'endstream');
      objek.add('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] '
          '/Resources << /Font << /F1 3 0 R /F2 4 0 R >> >> '
          '/Contents ${4 + i * 2} 0 R >>');
    }
    final keluar = StringBuffer('%PDF-1.4\n');
    final posisi = <int>[];
    for (var i = 0; i < objek.length; i++) {
      posisi.add(keluar.length);
      keluar.write('${i + 1} 0 obj\n${objek[i]}\nendobj\n');
    }
    final awalXref = keluar.length;
    keluar.write('xref\n0 ${objek.length + 1}\n');
    keluar.write('0000000000 65535 f \n');
    for (final p in posisi) {
      keluar.write('${p.toString().padLeft(10, '0')} 00000 n \n');
    }
    keluar.write('trailer\n<< /Size ${objek.length + 1} /Root 1 0 R >>\n'
        'startxref\n$awalXref\n%%EOF');
    return latin1.encode(keluar.toString());
  }

  static Future<File> excel(List<Transaksi> data) async {
    final urut = [...data]..sort((a, b) => a.tanggal.compareTo(b.tanggal));
    String selTeks(String kolom, int baris, String nilai) =>
        '<c r="$kolom$baris" t="inlineStr"><is><t>'
        '${_amanXml(nilai)}</t></is></c>';
    final barisXml = StringBuffer();
    const judul = ['Tanggal', 'Jenis', 'Kategori', 'Rekening', 'Catatan',
      'Jumlah (Rp)'];
    barisXml.write('<row r="1">');
    for (var i = 0; i < judul.length; i++) {
      barisXml.write(selTeks(String.fromCharCode(65 + i), 1, judul[i]));
    }
    barisXml.write('</row>');
    for (var i = 0; i < urut.length; i++) {
      final t = urut[i];
      final r = i + 2;
      final jumlah = (t.masuk ? t.jumlah : -t.jumlah) / 100;
      barisXml.write('<row r="$r">'
          '${selTeks('A', r, t.tanggal.toIso8601String().substring(0, 10))}'
          '${selTeks('B', r, t.masuk ? 'Pemasukan' : 'Pengeluaran')}'
          '${selTeks('C', r, t.kategori)}'
          '${selTeks('D', r, t.rekening)}'
          '${selTeks('E', r, t.catatan)}'
          '<c r="F$r"><v>${jumlah.toStringAsFixed(2)}</v></c>'
          '</row>');
    }
    final lembar = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<worksheet xmlns="http://schemas.openxmlformats.org/'
        'spreadsheetml/2006/main"><sheetData>$barisXml</sheetData>'
        '</worksheet>';
    final berkasZip = _buatZip({
      '[Content_Types].xml':
          '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
              '<Types xmlns="http://schemas.openxmlformats.org/package/'
              '2006/content-types">'
              '<Default Extension="rels" ContentType="application/vnd.'
              'openxmlformats-package.relationships+xml"/>'
              '<Default Extension="xml" ContentType="application/xml"/>'
              '<Override PartName="/xl/workbook.xml" ContentType='
              '"application/vnd.openxmlformats-officedocument.'
              'spreadsheetml.sheet.main+xml"/>'
              '<Override PartName="/xl/worksheets/sheet1.xml" ContentType='
              '"application/vnd.openxmlformats-officedocument.'
              'spreadsheetml.worksheet+xml"/></Types>',
      '_rels/.rels':
          '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
              '<Relationships xmlns="http://schemas.openxmlformats.org/'
              'package/2006/relationships"><Relationship Id="rId1" '
              'Type="http://schemas.openxmlformats.org/officeDocument/'
              '2006/relationships/officeDocument" '
              'Target="xl/workbook.xml"/></Relationships>',
      'xl/workbook.xml':
          '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
              '<workbook xmlns="http://schemas.openxmlformats.org/'
              'spreadsheetml/2006/main" xmlns:r="http://schemas.'
              'openxmlformats.org/officeDocument/2006/relationships">'
              '<sheets><sheet name="Transaksi" sheetId="1" r:id="rId1"/>'
              '</sheets></workbook>',
      'xl/_rels/workbook.xml.rels':
          '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
              '<Relationships xmlns="http://schemas.openxmlformats.org/'
              'package/2006/relationships"><Relationship Id="rId1" '
              'Type="http://schemas.openxmlformats.org/officeDocument/'
              '2006/relationships/worksheet" '
              'Target="worksheets/sheet1.xml"/></Relationships>',
      'xl/worksheets/sheet1.xml': lembar,
    });
    final dir = await getApplicationDocumentsDirectory();
    final berkas = File('${dir.path}/laporan-green-wallet-${_cap()}.xlsx');
    await berkas.writeAsBytes(berkasZip);
    return berkas;
  }

  static String _amanXml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  static int _crc32(List<int> data) {
    var crc = 0xFFFFFFFF;
    for (final b in data) {
      crc ^= b;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
      }
    }
    return crc ^ 0xFFFFFFFF;
  }

  /// Zip tanpa kompresi (stored) — cukup untuk .xlsx dan mudah
  /// diverifikasi; Excel/Sheets tetap membacanya normal.
  static List<int> _buatZip(Map<String, String> isi) {
    final keluar = BytesBuilder();
    final tengah = BytesBuilder();
    void tulis16(BytesBuilder b, int v) {
      b.addByte(v & 0xFF);
      b.addByte((v >> 8) & 0xFF);
    }

    void tulis32(BytesBuilder b, int v) {
      for (var i = 0; i < 4; i++) {
        b.addByte((v >> (8 * i)) & 0xFF);
      }
    }

    for (final e in isi.entries) {
      final nama = utf8.encode(e.key);
      final data = utf8.encode(e.value);
      final crc = _crc32(data);
      final posisi = keluar.length;
      tulis32(keluar, 0x04034b50);
      tulis16(keluar, 20);
      tulis16(keluar, 0x0800); // nama UTF-8
      tulis16(keluar, 0); // stored
      tulis16(keluar, 0);
      tulis16(keluar, 0x21); // tanggal DOS 1980-01-01
      tulis32(keluar, crc);
      tulis32(keluar, data.length);
      tulis32(keluar, data.length);
      tulis16(keluar, nama.length);
      tulis16(keluar, 0);
      keluar.add(nama);
      keluar.add(data);
      tulis32(tengah, 0x02014b50);
      tulis16(tengah, 20);
      tulis16(tengah, 20);
      tulis16(tengah, 0x0800);
      tulis16(tengah, 0);
      tulis16(tengah, 0);
      tulis16(tengah, 0x21);
      tulis32(tengah, crc);
      tulis32(tengah, data.length);
      tulis32(tengah, data.length);
      tulis16(tengah, nama.length);
      tulis16(tengah, 0);
      tulis16(tengah, 0);
      tulis16(tengah, 0);
      tulis16(tengah, 0);
      tulis32(tengah, 0);
      tulis32(tengah, posisi);
      tengah.add(nama);
    }
    final awalTengah = keluar.length;
    final tengahBytes = tengah.toBytes();
    keluar.add(tengahBytes);
    tulis32(keluar, 0x06054b50);
    tulis16(keluar, 0);
    tulis16(keluar, 0);
    tulis16(keluar, isi.length);
    tulis16(keluar, isi.length);
    tulis32(keluar, tengahBytes.length);
    tulis32(keluar, awalTengah);
    tulis16(keluar, 0);
    return keluar.toBytes();
  }
}

Future<int?> _dialogNominal(BuildContext context, String judul,
    {int awal = 0, String label = 'Nominal'}) async {
  final kontrol = TextEditingController(
      text: awal > 0 ? formatNominalSen(awal) : '');
  return showDialog<int>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(judul),
      content: TextField(
        controller: kontrol,
        autofocus: true,
        keyboardType:
            const TextInputType.numberWithOptions(decimal: true),
        inputFormatters: const [FormatNominalIndonesia()],
        decoration: InputDecoration(
            prefixText: 'Rp ',
            labelText: label,
            helperText: 'Titik ribuan & koma desimal otomatis'),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Batal')),
        FilledButton(
          onPressed: () =>
              Navigator.pop(ctx, parseNominalSen(kontrol.text) ?? 0),
          child: const Text('Simpan'),
        ),
      ],
    ),
  );
}

Future<bool> _dialogYakin(BuildContext context, String judul, String isi,
    String tombol) async {
  final hasil = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(judul),
      content: Text(isi),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal')),
        FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tombol)),
      ],
    ),
  );
  return hasil == true;
}

class HalamanTarget extends StatefulWidget {
  const HalamanTarget({super.key});
  @override
  State<HalamanTarget> createState() => _HalamanTargetState();
}

class _HalamanTargetState extends State<HalamanTarget> {
  List<TargetTabungan> _daftar = [];
  bool _memuat = true;

  @override
  void initState() {
    super.initState();
    _muat();
  }

  Future<void> _muat() async {
    final daftar = await FiturData.target(mentah: true);
    if (!mounted) return;
    setState(() {
      _daftar = daftar;
      _memuat = false;
    });
  }

  Future<void> _simpan() async {
    for (final e in _daftar) {
      if (e.diubahPada == 0) {
        e.diubahPada = DateTime.now().millisecondsSinceEpoch;
      }
    }
    await FiturData.simpanTarget(_daftar);
    await _muat();
  }

  Future<void> _tambahAtauUbah([TargetTabungan? lama]) async {
    final nama = TextEditingController(text: lama?.nama ?? '');
    final target = TextEditingController(
        text: lama != null && lama.target > 0
            ? formatNominalSen(lama.target)
            : '');
    var tanggal = lama?.tanggalTarget;
    final hasil = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(lama == null ? 'Tambah Target Tabungan' : 'Ubah Target'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: nama,
              maxLength: 60,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                  labelText: 'Nama target',
                  hintText: 'Contoh: Dana nikah'),
            ),
            TextField(
              controller: target,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: const [FormatNominalIndonesia()],
              decoration: const InputDecoration(
                  prefixText: 'Rp ', labelText: 'Jumlah target'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () async {
                final d = await showDatePicker(
                  context: ctx,
                  initialDate: tanggal ?? DateTime.now(),
                  firstDate: DateTime(2020),
                  lastDate: DateTime(2100),
                );
                if (d != null) setDlg(() => tanggal = d);
              },
              icon: const Icon(Icons.calendar_month),
              label: Text(tanggal == null
                  ? 'Tanggal target (boleh kosong)'
                  : labelTanggal(tanggal!)),
            ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Batal')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Simpan')),
          ],
        ),
      ),
    );
    if (hasil != true) return;
    final bersih = nama.text.trim();
    final nominal = parseNominalSen(target.text) ?? 0;
    if (bersih.isEmpty || nominal <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Isi nama dan jumlah target dulu ya.')));
      }
      return;
    }
    if (lama == null) {
      if (_daftar.where((e) => !e.terhapus).length >= 50) return;
      _daftar.add(TargetTabungan(
        id: _idFitur(),
        nama: bersih,
        target: nominal,
        tanggalTarget: tanggal,
        diubahPada: DateTime.now().millisecondsSinceEpoch,
      ));
    } else {
      lama
        ..nama = bersih
        ..target = nominal
        ..tanggalTarget = tanggal
        ..diubahPada = DateTime.now().millisecondsSinceEpoch;
    }
    await _simpan();
  }

  @override
  Widget build(BuildContext context) {
    final tampil = _daftar.where((e) => !e.terhapus).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Target Tabungan')),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _tambahAtauUbah(),
        child: const Icon(Icons.add),
      ),
      body: _memuat
          ? const Center(child: CircularProgressIndicator(color: _hijau))
          : tampil.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                        'Belum ada target tabungan.\nKetuk + untuk membuat target pertama.',
                        textAlign: TextAlign.center),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(18, 12, 18, 96),
                  itemCount: tampil.length,
                  itemBuilder: (_, i) {
                    final e = tampil[i];
                    return Card(
                      margin: const EdgeInsets.only(bottom: 12),
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              const LingkaranIkonPastel(
                                  ikon: Icons.savings,
                                  pasangan: PasanganWarna(
                                      Color(0xFF16B65B), Color(0xFFDDF4E9)),
                                  ukuran: 48),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  children: [
                                    Text(e.nama,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 16)),
                                    ValueListenableBuilder<bool>(
                                      valueListenable: nominalTersembunyi,
                                      builder: (_, __, ___) => Text(
                                          '${rpTampil(e.terkumpul)} dari '
                                          '${rpTampil(e.target)} • '
                                          '${persenTampil(e.persen * 100)}'),
                                    ),
                                    if (e.tanggalTarget != null)
                                      Text(
                                          'Target ${labelTanggal(e.tanggalTarget!)}',
                                          style: const TextStyle(
                                              color: Color(0xFF7FA08E),
                                              fontSize: 12)),
                                  ],
                                ),
                              ),
                              PopupMenuButton<String>(
                                onSelected: (aksi) async {
                                  if (aksi == 'ubah') {
                                    await _tambahAtauUbah(e);
                                  } else if (aksi == 'hapus' &&
                                      await _dialogYakin(
                                          context,
                                          'Hapus target?',
                                          'Target "${e.nama}" dihapus. '
                                              'Transaksi tidak ikut terhapus.',
                                          'Hapus')) {
                                    e
                                      ..terhapus = true
                                      ..diubahPada = DateTime.now()
                                          .millisecondsSinceEpoch;
                                    await _simpan();
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                      value: 'ubah', child: Text('Ubah')),
                                  PopupMenuItem(
                                      value: 'hapus', child: Text('Hapus')),
                                ],
                              ),
                            ]),
                            const SizedBox(height: 12),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(999),
                              child: LinearProgressIndicator(
                                value: e.persen,
                                minHeight: 10,
                                backgroundColor:
                                    _hijau.withValues(alpha: 0.15),
                                color: _hijau,
                              ),
                            ),
                            const SizedBox(height: 10),
                            Row(children: [
                              Expanded(
                                child: FilledButton.icon(
                                  onPressed: () async {
                                    final tambah = await _dialogNominal(
                                        context, 'Tambah Tabungan',
                                        label: 'Nominal ditabung');
                                    if (tambah == null || tambah <= 0) {
                                      return;
                                    }
                                    e
                                      ..terkumpul =
                                          (e.terkumpul + tambah)
                                              .clamp(0, _maksSen)
                                      ..diubahPada = DateTime.now()
                                          .millisecondsSinceEpoch;
                                    await _simpan();
                                  },
                                  icon: const Icon(Icons.add),
                                  label: const Text('Tambah Dana'),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: OutlinedButton(
                                  onPressed: () async {
                                    final kurang = await _dialogNominal(
                                        context, 'Kurangi Tabungan',
                                        label: 'Nominal diambil');
                                    if (kurang == null || kurang <= 0) {
                                      return;
                                    }
                                    e
                                      ..terkumpul =
                                          (e.terkumpul - kurang)
                                              .clamp(0, _maksSen)
                                      ..diubahPada = DateTime.now()
                                          .millisecondsSinceEpoch;
                                    await _simpan();
                                  },
                                  child: const Text('Ambil Dana'),
                                ),
                              ),
                            ]),
                          ],
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

class HalamanRekening extends StatefulWidget {
  const HalamanRekening(
      {super.key, required this.data, required this.muatUlang});
  final List<Transaksi> data;
  final Future<void> Function() muatUlang;
  @override
  State<HalamanRekening> createState() => _HalamanRekeningState();
}

class _HalamanRekeningState extends State<HalamanRekening> {
  List<Rekening> _daftar = [];
  bool _memuat = true;

  @override
  void initState() {
    super.initState();
    _muat();
  }

  Future<void> _muat() async {
    var daftar = await FiturData.rekening(mentah: true);
    if (daftar.where((e) => !e.terhapus).isEmpty) {
      daftar = [
        Rekening(
            id: 'utama',
            nama: 'Utama',
            jenis: 'Tunai',
            diubahPada: DateTime.now().millisecondsSinceEpoch)
      ];
      await FiturData.simpanRekening(daftar);
    }
    if (!mounted) return;
    setState(() {
      _daftar = daftar;
      _memuat = false;
    });
  }

  Future<void> _tambahAtauUbah([Rekening? lama]) async {
    final nama = TextEditingController(text: lama?.nama ?? '');
    final saldo = TextEditingController(
        text: lama != null && lama.saldoAwal > 0
            ? formatNominalSen(lama.saldoAwal)
            : '');
    var jenis = lama?.jenis ?? 'Bank';
    final hasil = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(lama == null ? 'Tambah Rekening' : 'Ubah Rekening'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: nama,
              maxLength: 40,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                  labelText: 'Nama rekening',
                  hintText: 'Contoh: BCA, DANA, Tunai'),
            ),
            DropdownButtonFormField<String>(
              initialValue: jenis,
              decoration: const InputDecoration(labelText: 'Jenis'),
              items: const ['Tunai', 'Bank', 'Dompet Digital', 'Lainnya']
                  .map((j) => DropdownMenuItem(value: j, child: Text(j)))
                  .toList(),
              onChanged: (v) => setDlg(() => jenis = v ?? jenis),
            ),
            TextField(
              controller: saldo,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: const [FormatNominalIndonesia()],
              decoration: const InputDecoration(
                  prefixText: 'Rp ',
                  labelText: 'Saldo awal',
                  helperText: 'Saldo sebelum transaksi dicatat di sini'),
            ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Batal')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Simpan')),
          ],
        ),
      ),
    );
    if (hasil != true) return;
    final bersih = nama.text.trim();
    if (bersih.isEmpty) return;
    final bentrok = _daftar.any((e) =>
        !e.terhapus &&
        e.id != lama?.id &&
        e.nama.toLowerCase() == bersih.toLowerCase());
    if (bentrok) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Nama rekening sudah ada.')));
      }
      return;
    }
    if (lama == null) {
      if (_daftar.where((e) => !e.terhapus).length >= 20) return;
      _daftar.add(Rekening(
        id: _idFitur(),
        nama: bersih,
        jenis: jenis,
        saldoAwal: parseNominalSen(saldo.text) ?? 0,
        diubahPada: DateTime.now().millisecondsSinceEpoch,
      ));
    } else {
      final namaLama = lama.nama;
      lama
        ..nama = bersih
        ..jenis = jenis
        ..saldoAwal = parseNominalSen(saldo.text) ?? 0
        ..diubahPada = DateTime.now().millisecondsSinceEpoch;
      if (namaLama != bersih) {
        // Transaksi lama ikut pindah nama rekeningnya.
        final d = await Db.db;
        await d.update(
            'transaksi',
            {
              'rekening': bersih,
              'diubah_pada': DateTime.now().millisecondsSinceEpoch,
            },
            where: 'rekening = ?',
            whereArgs: [namaLama]);
        unawaited(Cloud.sinkronkan());
      }
    }
    await FiturData.simpanRekening(_daftar);
    await widget.muatUlang();
    await _muat();
  }

  @override
  Widget build(BuildContext context) {
    final tampil = _daftar.where((e) => !e.terhapus).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Rekening')),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _tambahAtauUbah(),
        child: const Icon(Icons.add),
      ),
      body: _memuat
          ? const Center(child: CircularProgressIndicator(color: _hijau))
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 96),
              itemCount: tampil.length,
              itemBuilder: (_, i) {
                final e = tampil[i];
                final saldo = FiturData.saldoRekening(e, widget.data);
                return Card(
                  margin: const EdgeInsets.only(bottom: 12),
                  child: ListTile(
                    leading: const LingkaranIkonPastel(
                        ikon: Icons.account_balance_wallet,
                        pasangan: PasanganWarna(
                            Color(0xFF399BE5), Color(0xFFDDEFFA)),
                        ukuran: 50),
                    title: Text(e.nama,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                    subtitle: ValueListenableBuilder<bool>(
                      valueListenable: nominalTersembunyi,
                      builder: (_, __, ___) =>
                          Text('${e.jenis} • Saldo ${rpTampil(saldo)}'),
                    ),
                    trailing: PopupMenuButton<String>(
                      onSelected: (aksi) async {
                        if (aksi == 'ubah') {
                          await _tambahAtauUbah(e);
                        } else if (aksi == 'hapus') {
                          if (tampil.length <= 1) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                    content: Text(
                                        'Minimal satu rekening harus ada.')));
                            return;
                          }
                          if (await _dialogYakin(
                              context,
                              'Hapus rekening?',
                              'Rekening "${e.nama}" dihapus dari daftar. '
                                  'Transaksinya tetap ada.',
                              'Hapus')) {
                            e
                              ..terhapus = true
                              ..diubahPada =
                                  DateTime.now().millisecondsSinceEpoch;
                            await FiturData.simpanRekening(_daftar);
                            await _muat();
                          }
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'ubah', child: Text('Ubah')),
                        PopupMenuItem(value: 'hapus', child: Text('Hapus')),
                      ],
                    ),
                    onTap: () => _tambahAtauUbah(e),
                  ),
                );
              },
            ),
    );
  }
}

class HalamanHutang extends StatefulWidget {
  const HalamanHutang({super.key});
  @override
  State<HalamanHutang> createState() => _HalamanHutangState();
}

class _HalamanHutangState extends State<HalamanHutang> {
  List<HutangPiutang> _daftar = [];
  bool _memuat = true;

  @override
  void initState() {
    super.initState();
    _muat();
  }

  Future<void> _muat() async {
    final daftar = await FiturData.hutang(mentah: true);
    if (!mounted) return;
    setState(() {
      _daftar = daftar;
      _memuat = false;
    });
  }

  Future<void> _simpan() async {
    await FiturData.simpanHutang(_daftar);
    await _muat();
  }

  Future<void> _tambahAtauUbah([HutangPiutang? lama]) async {
    final nama = TextEditingController(text: lama?.nama ?? '');
    final jumlah = TextEditingController(
        text: lama != null && lama.jumlah > 0
            ? formatNominalSen(lama.jumlah)
            : '');
    final catatan = TextEditingController(text: lama?.catatan ?? '');
    var jenis = lama?.jenis ?? 'hutang';
    var tempo = lama?.jatuhTempo;
    final hasil = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(lama == null ? 'Tambah Hutang/Piutang' : 'Ubah Catatan'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'hutang', label: Text('Hutang Saya')),
                  ButtonSegment(value: 'piutang', label: Text('Piutang')),
                ],
                selected: {jenis},
                onSelectionChanged: (v) => setDlg(() => jenis = v.first),
              ),
              TextField(
                controller: nama,
                maxLength: 60,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(
                    labelText: 'Nama orang/pihak',
                    hintText: 'Contoh: Budi'),
              ),
              TextField(
                controller: jumlah,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: const [FormatNominalIndonesia()],
                decoration: const InputDecoration(
                    prefixText: 'Rp ', labelText: 'Jumlah'),
              ),
              TextField(
                controller: catatan,
                maxLength: 200,
                decoration: const InputDecoration(
                    labelText: 'Catatan (boleh kosong)'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () async {
                  final d = await showDatePicker(
                    context: ctx,
                    initialDate: tempo ?? DateTime.now(),
                    firstDate: DateTime(2020),
                    lastDate: DateTime(2100),
                  );
                  if (d != null) setDlg(() => tempo = d);
                },
                icon: const Icon(Icons.event),
                label: Text(tempo == null
                    ? 'Jatuh tempo (boleh kosong)'
                    : 'Jatuh tempo ${labelTanggal(tempo!)}'),
              ),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Batal')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Simpan')),
          ],
        ),
      ),
    );
    if (hasil != true) return;
    final bersih = nama.text.trim();
    final nominal = parseNominalSen(jumlah.text) ?? 0;
    if (bersih.isEmpty || nominal <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Isi nama dan jumlah dulu ya.')));
      }
      return;
    }
    if (lama == null) {
      if (_daftar.where((e) => !e.terhapus).length >= 100) return;
      _daftar.add(HutangPiutang(
        id: _idFitur(),
        jenis: jenis,
        nama: bersih,
        jumlah: nominal,
        jatuhTempo: tempo,
        catatan: catatan.text.trim(),
        diubahPada: DateTime.now().millisecondsSinceEpoch,
      ));
    } else {
      lama
        ..jenis = jenis
        ..nama = bersih
        ..jumlah = nominal
        ..jatuhTempo = tempo
        ..catatan = catatan.text.trim()
        ..diubahPada = DateTime.now().millisecondsSinceEpoch;
    }
    await _simpan();
  }

  @override
  Widget build(BuildContext context) {
    final tampil = _daftar.where((e) => !e.terhapus).toList()
      ..sort((a, b) {
        if (a.lunas != b.lunas) return a.lunas ? 1 : -1;
        final ta = a.jatuhTempo ?? DateTime(2100);
        final tb = b.jatuhTempo ?? DateTime(2100);
        return ta.compareTo(tb);
      });
    final totalHutang = tampil
        .where((e) => e.jenis == 'hutang' && !e.lunas)
        .fold(0, (s, e) => s + e.jumlah);
    final totalPiutang = tampil
        .where((e) => e.jenis == 'piutang' && !e.lunas)
        .fold(0, (s, e) => s + e.jumlah);
    return Scaffold(
      appBar: AppBar(title: const Text('Hutang & Piutang')),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _tambahAtauUbah(),
        child: const Icon(Icons.add),
      ),
      body: _memuat
          ? const Center(child: CircularProgressIndicator(color: _hijau))
          : ListView(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 96),
              children: [
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: ValueListenableBuilder<bool>(
                      valueListenable: nominalTersembunyi,
                      builder: (_, __, ___) => Row(children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('Hutang belum lunas'),
                              Text(rpTampil(totalHutang),
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      color: _merah,
                                      fontSize: 17)),
                            ],
                          ),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('Piutang belum lunas'),
                              Text(rpTampil(totalPiutang),
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      color: _hijau,
                                      fontSize: 17)),
                            ],
                          ),
                        ),
                      ]),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                if (tampil.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                        'Belum ada catatan hutang atau piutang.\nKetuk + untuk menambah.',
                        textAlign: TextAlign.center),
                  ),
                for (final e in tampil)
                  Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    child: ListTile(
                      leading: LingkaranIkonPastel(
                        ikon: e.jenis == 'hutang'
                            ? Icons.arrow_upward
                            : Icons.arrow_downward,
                        pasangan: e.jenis == 'hutang'
                            ? const PasanganWarna(
                                Color(0xFFE05252), Color(0xFFFBE3E3))
                            : const PasanganWarna(
                                Color(0xFF16B65B), Color(0xFFDDF4E9)),
                        ukuran: 48,
                      ),
                      title: Text(
                          '${e.jenis == 'hutang' ? 'Hutang ke' : 'Piutang dari'} ${e.nama}',
                          style: TextStyle(
                              fontWeight: FontWeight.bold,
                              decoration: e.lunas
                                  ? TextDecoration.lineThrough
                                  : null)),
                      subtitle: ValueListenableBuilder<bool>(
                        valueListenable: nominalTersembunyi,
                        builder: (_, __, ___) => Text(
                            '${rpTampil(e.jumlah)}'
                            '${e.lunas ? ' • Lunas' : ''}'
                            '${e.jatuhTempo != null ? ' • Jatuh tempo ${labelTanggal(e.jatuhTempo!)}' : ''}'
                            '${e.lewatTempo ? ' • LEWAT TEMPO' : ''}'
                            '${e.catatan.isEmpty ? '' : '\n${e.catatan}'}'),
                      ),
                      trailing: PopupMenuButton<String>(
                        onSelected: (aksi) async {
                          if (aksi == 'lunas') {
                            e
                              ..lunas = !e.lunas
                              ..diubahPada =
                                  DateTime.now().millisecondsSinceEpoch;
                            await _simpan();
                          } else if (aksi == 'ubah') {
                            await _tambahAtauUbah(e);
                          } else if (aksi == 'hapus' &&
                              await _dialogYakin(context, 'Hapus catatan?',
                                  'Catatan untuk "${e.nama}" dihapus.',
                                  'Hapus')) {
                            e
                              ..terhapus = true
                              ..diubahPada =
                                  DateTime.now().millisecondsSinceEpoch;
                            await _simpan();
                          }
                        },
                        itemBuilder: (_) => [
                          PopupMenuItem(
                              value: 'lunas',
                              child: Text(e.lunas
                                  ? 'Tandai belum lunas'
                                  : 'Tandai lunas')),
                          const PopupMenuItem(
                              value: 'ubah', child: Text('Ubah')),
                          const PopupMenuItem(
                              value: 'hapus', child: Text('Hapus')),
                        ],
                      ),
                      onTap: () => _tambahAtauUbah(e),
                    ),
                  ),
              ],
            ),
    );
  }
}

class HalamanKeamanan extends StatefulWidget {
  const HalamanKeamanan({super.key});
  @override
  State<HalamanKeamanan> createState() => _HalamanKeamananState();
}

class _HalamanKeamananState extends State<HalamanKeamanan> {
  bool _pin = false;
  bool _biometrik = false;
  bool _dukungBiometrik = false;
  bool _memuat = true;

  @override
  void initState() {
    super.initState();
    _muat();
  }

  Future<void> _muat() async {
    final pin = await KunciAplikasi.pinAktif();
    final bio = await KunciAplikasi.biometrikAktif();
    final dukung = await KunciAplikasi.perangkatDukungBiometrik();
    if (!mounted) return;
    setState(() {
      _pin = pin;
      _biometrik = bio;
      _dukungBiometrik = dukung;
      _memuat = false;
    });
  }

  Future<String?> _dialogPin(String judul) async {
    final kontrol = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(judul),
        content: TextField(
          controller: kontrol,
          autofocus: true,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 6,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: const InputDecoration(
              labelText: 'PIN 6 angka', counterText: ''),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Batal')),
          FilledButton(
            onPressed: () {
              if (kontrol.text.length == 6) {
                Navigator.pop(ctx, kontrol.text);
              }
            },
            child: const Text('Lanjut'),
          ),
        ],
      ),
    );
  }

  Future<void> _ubahPin(bool v) async {
    if (v) {
      final yakin = await _dialogYakin(
          context,
          'Nyalakan kunci PIN?',
          'Aplikasi akan meminta PIN setiap dibuka. '
              'Catat PIN-mu di tempat aman: kalau lupa, tidak ada '
              'jalan pintas untuk membukanya dan data lokal harus '
              'dihapus. PIN hanya tersimpan sebagai hash di HP ini.',
          'Lanjut');
      if (!yakin || !mounted) return;
      final pin1 = await _dialogPin('Buat PIN baru');
      if (pin1 == null || !mounted) return;
      final pin2 = await _dialogPin('Ulangi PIN baru');
      if (pin2 == null || !mounted) return;
      if (pin1 != pin2) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('PIN tidak sama, coba lagi.')));
        return;
      }
      await KunciAplikasi.aturPin(pin1);
    } else {
      final pin = await _dialogPin('Masukkan PIN untuk mematikan');
      if (pin == null || !mounted) return;
      if (!await KunciAplikasi.cocok(pin)) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('PIN salah.')));
        }
        return;
      }
      await KunciAplikasi.matikan();
    }
    await _muat();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Keamanan')),
      body: _memuat
          ? const Center(child: CircularProgressIndicator(color: _hijau))
          : ListView(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 32),
              children: [
                Card(
                  child: Column(children: [
                    SwitchListTile(
                      secondary: const Icon(Icons.pin, color: _hijau),
                      title: const Text('Kunci PIN'),
                      subtitle: Text(_pin
                          ? 'Aktif — PIN diminta saat aplikasi dibuka'
                          : 'Mati'),
                      value: _pin,
                      activeThumbColor: _hijau,
                      onChanged: _ubahPin,
                    ),
                    const Divider(height: 1, indent: 56),
                    SwitchListTile(
                      secondary:
                          const Icon(Icons.fingerprint, color: _hijau),
                      title: const Text('Buka dengan Biometrik'),
                      subtitle: Text(!_pin
                          ? 'Nyalakan kunci PIN dulu'
                          : !_dukungBiometrik
                              ? 'Perangkat tidak mendukung biometrik '
                                  'atau belum ada sidik jari/wajah terdaftar'
                              : _biometrik
                                  ? 'Aktif — sidik jari/wajah bisa dipakai'
                                  : 'Mati'),
                      value: _biometrik,
                      activeThumbColor: _hijau,
                      onChanged: (!_pin || !_dukungBiometrik)
                          ? null
                          : (v) async {
                              if (v &&
                                  !await KunciAplikasi
                                      .autentikasiBiometrik()) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context)
                                      .showSnackBar(const SnackBar(
                                          content: Text(
                                              'Biometrik gagal, fitur '
                                              'tidak dinyalakan.')));
                                }
                                return;
                              }
                              await Db.simpanPengaturan(
                                  'biometrik_aktif', v ? '1' : '0',
                                  keCloud: false);
                              await _muat();
                            },
                    ),
                  ]),
                ),
                const SizedBox(height: 12),
                const Text(
                    'PIN dan biometrik hanya mengunci tampilan aplikasi '
                    'di HP ini. Keduanya tidak dikirim ke internet dan '
                    'tidak menggantikan kunci layar HP.',
                    style: TextStyle(color: Color(0xFF7FA08E))),
              ],
            ),
    );
  }
}

class LayarKunci extends StatefulWidget {
  const LayarKunci({super.key, required this.terbuka});
  final VoidCallback terbuka;
  @override
  State<LayarKunci> createState() => _LayarKunciState();
}

class _LayarKunciState extends State<LayarKunci> {
  final _kontrol = TextEditingController();
  int _salah = 0;
  DateTime? _tungguSampai;
  bool _biometrik = false;

  @override
  void initState() {
    super.initState();
    KunciAplikasi.biometrikAktif().then((v) {
      if (!mounted) return;
      setState(() => _biometrik = v);
      if (v) _cobaBiometrik();
    });
  }

  Future<void> _cobaBiometrik() async {
    if (await KunciAplikasi.autentikasiBiometrik() && mounted) {
      widget.terbuka();
    }
  }

  Future<void> _buka() async {
    final tunggu = _tungguSampai;
    if (tunggu != null && DateTime.now().isBefore(tunggu)) {
      final detik = tunggu.difference(DateTime.now()).inSeconds + 1;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Terlalu banyak PIN salah. Tunggu $detik detik.')));
      return;
    }
    if (await KunciAplikasi.cocok(_kontrol.text)) {
      widget.terbuka();
      return;
    }
    _kontrol.clear();
    setState(() {
      _salah++;
      if (_salah >= 5) {
        _salah = 0;
        _tungguSampai = DateTime.now().add(const Duration(seconds: 30));
      }
    });
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('PIN salah.')));
    }
  }

  @override
  void dispose() {
    _kontrol.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const LingkaranIkonPastel(
                  ikon: Icons.lock,
                  pasangan:
                      PasanganWarna(Color(0xFF16B65B), Color(0xFFDDF4E9)),
                  ukuran: 84,
                  aktif: true),
              const SizedBox(height: 18),
              const Text('Green Wallet Terkunci',
                  style: TextStyle(
                      fontSize: 22, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              const Text('Masukkan PIN 6 angka untuk membuka.',
                  textAlign: TextAlign.center),
              const SizedBox(height: 22),
              TextField(
                controller: _kontrol,
                autofocus: true,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 6,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 24, letterSpacing: 8),
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(
                    labelText: 'PIN', counterText: ''),
                onSubmitted: (_) => _buka(),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _buka,
                icon: const Icon(Icons.lock_open),
                label: const Text('Buka'),
              ),
              if (_biometrik) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _cobaBiometrik,
                  icon: const Icon(Icons.fingerprint),
                  label: const Text('Buka dengan Biometrik'),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------ konfirmasi notifikasi
/// Lembar konfirmasi draf dari notifikasi. TIDAK ada yang tersimpan
/// sebelum pengguna menekan Simpan di sini (atau di formulir edit).
class KonfirmasiNotif extends StatefulWidget {
  const KonfirmasiNotif(
      {super.key, required this.draf, required this.selesai});
  final List<DrafNotif> draf;
  final VoidCallback selesai;
  @override
  State<KonfirmasiNotif> createState() => _KonfirmasiNotifState();
}

class _KonfirmasiNotifState extends State<KonfirmasiNotif> {
  late List<DrafNotif> _daftar;

  @override
  void initState() {
    super.initState();
    _daftar = List.of(widget.draf);
  }

  Future<void> _simpan(DrafNotif d) async {
    await Db.simpan(d.keTransaksi());
    await Db.tandaiNotifDiproses(d.notif.id);
    if (!mounted) return;
    setState(() => _daftar.remove(d));
    widget.selesai();
    if (_daftar.isEmpty && mounted) Navigator.pop(context);
  }

  Future<void> _abaikan(DrafNotif d) async {
    await Db.tandaiNotifDiproses(d.notif.id);
    if (!mounted) return;
    setState(() => _daftar.remove(d));
    widget.selesai();
    if (_daftar.isEmpty && mounted) Navigator.pop(context);
  }

  Future<void> _editDetail(DrafNotif d) async {
    final hasil = await Navigator.push<bool>(
      context,
      ruteHalus(TambahTransaksi(awal: d.keTransaksi())),
    );
    if (hasil == true) {
      await Db.tandaiNotifDiproses(d.notif.id);
      if (!mounted) return;
      setState(() => _daftar.remove(d));
      widget.selesai();
      if (_daftar.isEmpty && mounted) Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.85),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _hijau.withValues(alpha: 0.16),
                      border: Border.all(
                          color: _mint.withValues(alpha: 0.45)),
                    ),
                    child: const Icon(Icons.center_focus_strong,
                        color: _mint, size: 28),
                  ),
                  const SizedBox(width: 14),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Terdeteksi transaksi',
                            style: TextStyle(
                                fontSize: 21,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.3)),
                        SizedBox(height: 4),
                        Text(
                            'Kami menemukan transaksi terbaru dari '
                            'notifikasi bank/dompet digital kamu. Periksa '
                            'dulu — belum ada yang tersimpan.',
                            style: TextStyle(color: Color(0xFF7FA08E))),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                itemCount: _daftar.length,
                itemBuilder: (_, i) {
                  final d = _daftar[i];
                  final pilihan = d.jenis == 'pemasukan'
                      ? sumberPemasukan
                      : kategoriPengeluaran;
                  if (!pilihan.contains(d.kategori)) {
                    d.kategori = pilihan.last;
                  }
                  return Card(
                    margin: const EdgeInsets.only(bottom: 12),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(children: [
                            LingkaranIkonKategori(
                                kategori: d.kategori,
                                jenis: d.jenis,
                                ukuran: 48,
                                aktif: true),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment:
                                    CrossAxisAlignment.start,
                                children: [
                                  Text(d.merchant,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 16)),
                                  Text(
                                      '${d.notif.app} • '
                                      '${labelTanggal(d.notif.waktu)}',
                                      style: const TextStyle(
                                          color: Color(0xFF7FA08E),
                                          fontSize: 12)),
                                ],
                              ),
                            ),
                            Text(
                              '${d.jenis == 'pemasukan' ? '+' : '-'}'
                              '${rp(d.jumlah)}',
                              style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 16,
                                  color: d.jenis == 'pemasukan'
                                      ? _hijau
                                      : _merah),
                            ),
                          ]),
                          const SizedBox(height: 12),
                          Row(children: [
                            ChoiceChip(
                              label: const Text('Pengeluaran'),
                              selected: d.jenis == 'pengeluaran',
                              onSelected: (_) => setState(
                                  () => d.jenis = 'pengeluaran'),
                            ),
                            const SizedBox(width: 8),
                            ChoiceChip(
                              label: const Text('Pemasukan'),
                              selected: d.jenis == 'pemasukan',
                              onSelected: (_) => setState(
                                  () => d.jenis = 'pemasukan'),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: DropdownButton<String>(
                                value: d.kategori,
                                isExpanded: true,
                                items: pilihan
                                    .map((k) => DropdownMenuItem(
                                          value: k,
                                          child: Row(
                                            mainAxisSize:
                                                MainAxisSize.min,
                                            children: [
                                              LingkaranIkonKategori(
                                                  kategori: k,
                                                  jenis: d.jenis,
                                                  ukuran: 28),
                                              const SizedBox(width: 8),
                                              Flexible(child: Text(k)),
                                            ],
                                          ),
                                        ))
                                    .toList(),
                                onChanged: (v) => setState(
                                    () => d.kategori = v ?? d.kategori),
                              ),
                            ),
                          ]),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                flex: 3,
                                child: FilledButton.icon(
                                  onPressed: () => _simpan(d),
                                  icon: const Icon(Icons.check),
                                  label: const Text('Simpan'),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                flex: 2,
                                child: OutlinedButton(
                                  onPressed: () => _abaikan(d),
                                  child: const Text('Abaikan'),
                                ),
                              ),
                            ],
                          ),
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton(
                              onPressed: () => _editDetail(d),
                              child: const Text('Ubah Detail'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------- tambah / edit
class TambahTransaksi extends StatefulWidget {
  const TambahTransaksi({super.key, this.awal, this.jenisAwal = 'pengeluaran'});
  final Transaksi? awal;
  final String jenisAwal;
  @override
  State<TambahTransaksi> createState() => _TambahTransaksiState();
}

class _TambahTransaksiState extends State<TambahTransaksi> {
  late String _jenis;
  late String _kategori;
  late DateTime _tanggal;
  late final TextEditingController _jumlah;
  late final TextEditingController _catatan;
  List<Pocket> _pocket = [];
  String _rekening = 'Utama';
  List<Rekening> _daftarRekening = [];

  List<String> get _pilihan => [
        ...(_jenis == 'pemasukan' ? sumberPemasukan : kategoriPengeluaran),
        ..._pocket.where((p) => p.jenis == _jenis).map((p) => p.nama),
      ];

  @override
  void initState() {
    super.initState();
    final a = widget.awal;
    _jenis = a?.jenis ?? widget.jenisAwal;
    _kategori = a == null
        ? _pilihan.first
        : (_jenis == 'pemasukan'
            ? (_pilihan.contains(a.kategori) ? a.kategori : _pilihan.first)
            : namaKategoriBaru(a.kategori));
    _tanggal = a?.tanggal ?? DateTime.now();
    _jumlah = TextEditingController(
        text: (a != null && a.jumlah > 0)
            ? formatNominalSen(a.jumlah)
            : '');
    _catatan = TextEditingController(text: a?.catatan ?? '');
    _rekening = a?.rekening ?? 'Utama';
    _muatPocket();
    _muatRekening();
  }

  Future<void> _muatPocket() async {
    await Db.muatPocketCache();
    final semua = [
      ...await Db.pockets('pengeluaran'),
      ...await Db.pockets('pemasukan'),
    ];
    if (!mounted) return;
    setState(() {
      _pocket = semua;
      final awal = widget.awal;
      if (awal != null && _pilihan.contains(awal.kategori)) {
        _kategori = awal.kategori;
      }
    });
  }

  Future<void> _muatRekening() async {
    final daftar = await FiturData.rekening();
    if (!mounted) return;
    setState(() {
      _daftarRekening = daftar;
      if (!daftar.any((r) => r.nama == _rekening)) {
        _rekening = daftar.first.nama;
      }
    });
  }

  Future<void> _dialogPocket([Pocket? lama]) async {
    final nama = TextEditingController(text: lama?.nama ?? '');
    var ikon = lama?.ikon ?? 'lainnya';
    var ikonManual = lama != null;
    var warnaManual = lama != null;
    var pasangan = lama != null
        ? pasanganUntukWarna(Color(lama.warna))
        : pasanganBawaanIkonPocket(ikon);
    // Warna pocket lama di luar palet tetap ditampilkan sebagai pilihan.
    final palet = <PasanganWarna>[
      if (!pilihanPasanganPocket
          .any((x) => x.ikon == pasangan.ikon))
        pasangan,
      ...pilihanPasanganPocket,
    ];
    final hasil = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          insetPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          title: Text(lama == null ? 'Tambah Kantong' : 'Ubah Kantong'),
          content: SizedBox(
            width: double.maxFinite,
            height: (MediaQuery.sizeOf(ctx).height * 0.72).clamp(420, 620),
            child: Column(children: [
              TextField(
                controller: nama,
                maxLength: 40,
                textCapitalization: TextCapitalization.words,
                onChanged: (v) => setDlg(() {
                  if (!ikonManual) {
                    ikon = saranIkonPocket(v);
                    if (!warnaManual) {
                      pasangan = pasanganBawaanIkonPocket(ikon);
                    }
                  }
                }),
                decoration: const InputDecoration(
                    labelText: 'Nama kantong', hintText: 'Contoh: Perawatan Kulit'),
              ),
              if (!ikonManual && nama.text.trim().isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('Ikon disarankan otomatis dari nama kantong.',
                        style: Theme.of(ctx).textTheme.bodySmall),
                  ),
                ),
              const SizedBox(height: 14),
              // Pratinjau sama seperti ubin kategori halaman awal:
              // lingkaran pastel besar + ikon solid besar.
              Row(children: [
                LingkaranIkonPastel(
                  ikon: pilihanIkonPocket[ikon] ?? Icons.help_center,
                  pasangan: pasangan,
                  ukuran: 72,
                  aktif: true,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          nama.text.trim().isEmpty
                              ? 'Kantong baru'
                              : nama.text.trim(),
                          style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.bold)),
                      const Text(
                          'Lingkaran pastel + warna otomatis berpasangan',
                          style: TextStyle(fontSize: 12)),
                    ],
                  ),
                ),
              ]),
              const SizedBox(height: 16),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Ikon',
                          style: Theme.of(ctx).textTheme.titleSmall),
                      const SizedBox(height: 10),
                      // Grid sama gaya halaman awal Tambah Transaksi:
                      // lingkaran 64 + ikon 34, bukan chip lebar
                      // berikon kecil. Grid tidak scroll sendiri;
                      // yang scroll seluruh area ini.
                      GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 4,
                          mainAxisSpacing: 14,
                          crossAxisSpacing: 10,
                          childAspectRatio: 0.78,
                        ),
                        itemCount: pilihanIkonPocket.length,
                        itemBuilder: (_, i) {
                          final e =
                              pilihanIkonPocket.entries.elementAt(i);
                          final aktif = ikon == e.key;
                          final pasanganIkon = aktif
                              ? pasangan
                              : pasanganBawaanIkonPocket(e.key);
                          return GestureDetector(
                            onTap: () => setDlg(() {
                              ikon = e.key;
                              ikonManual = true;
                              if (!warnaManual) {
                                pasangan =
                                    pasanganBawaanIkonPocket(e.key);
                              }
                            }),
                            child: AnimatedScale(
                              scale: aktif ? 1.08 : 1.0,
                              duration:
                                  const Duration(milliseconds: 220),
                              curve: Curves.easeOutBack,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  LingkaranIkonPastel(
                                    ikon: e.value,
                                    pasangan: pasanganIkon,
                                    ukuran: 58,
                                    aktif: aktif,
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    labelIkon(e.key),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: aktif
                                          ? FontWeight.bold
                                          : FontWeight.normal,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 16),
                      Text('Warna',
                          style: Theme.of(ctx).textTheme.titleSmall),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        children: palet
                            .map((pasanganPilihan) => GestureDetector(
                                  onTap: () => setDlg(() {
                                      pasangan = pasanganPilihan;
                                      warnaManual = true;
                                    }),
                                  child: Container(
                                    width: 50,
                                    height: 50,
                                    decoration: BoxDecoration(
                                      color: pasanganPilihan.latar,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                          color: pasangan.ikon ==
                                                  pasanganPilihan.ikon
                                              ? _hijau
                                              : Colors.transparent,
                                          width: 3),
                                    ),
                                    child: pasangan.ikon ==
                                            pasanganPilihan.ikon
                                        ? Icon(Icons.check,
                                            color: pasanganPilihan.ikon,
                                            size: 26)
                                        : Center(
                                            child: Container(
                                              width: 20,
                                              height: 20,
                                              decoration: BoxDecoration(
                                                color:
                                                    pasanganPilihan.ikon,
                                                shape: BoxShape.circle,
                                              ),
                                            ),
                                          ),
                                  ),
                                ))
                            .toList(),
                      ),
                      const SizedBox(height: 8),
                    ],
                  ),
                ),
              ),
            ]),
          ),
          actions: [
            if (lama != null)
              TextButton(
                  onPressed: () => Navigator.pop(ctx, 'hapus'),
                  child: const Text('Hapus',
                      style: TextStyle(color: _merah))),
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Batal')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, 'simpan'),
                child: const Text('Simpan')),
          ],
        ),
      ),
    );
    if (hasil == null || !mounted) return;
    if (hasil == 'hapus' && lama != null) {
      await Db.hapusPocket(lama);
      if (!mounted) return;
      setState(() {
        if (_kategori == lama.nama) _kategori = _pilihan.first;
      });
      await _muatPocket();
      return;
    }
    final bersih = nama.text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (bersih.isEmpty) return;
    final bentrok = _pilihan.any((k) =>
        k.toLowerCase() == bersih.toLowerCase() &&
        k.toLowerCase() != lama?.nama.toLowerCase());
    if (bentrok) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Nama kantong sudah ada di jenis ini.')));
      return;
    }
    final namaLama = lama?.nama;
    final p = lama ??
        Pocket(jenis: _jenis, nama: bersih, ikon: ikon, warna: pasangan.ikon.toARGB32());
    p
      ..jenis = _jenis
      ..nama = bersih
      ..ikon = ikon
      ..warna = pasangan.ikon.toARGB32();
    await Db.simpanPocket(p);
    if (namaLama != null) {
      await Db.gantiNamaPocket(_jenis, namaLama, bersih);
    }
    if (!mounted) return;
    setState(() => _kategori = bersih);
    await _muatPocket();
    if (mounted) setState(() => _kategori = bersih);
  }

  @override
  void dispose() {
    _jumlah.dispose();
    _catatan.dispose();
    super.dispose();
  }

  Future<void> _scanDiFormulir() async {
    final draf = await scanStruk(context);
    if (draf == null || !mounted) return;
    setState(() {
      _jenis = 'pengeluaran';
      _kategori = draf.kategori;
      _tanggal = draf.tanggal;
      _jumlah.text =
          draf.jumlah > 0 ? formatNominalSen(draf.jumlah) : '';
      _catatan.text = draf.catatan;
    });
  }

  Future<void> _simpan() async {
    final jumlah = parseNominalSen(_jumlah.text) ?? 0;
    if (jumlah <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(
              'Isi nominalnya dulu ya, contoh 25.000 atau 25.000,50.')));
      return;
    }
    await Db.simpan(Transaksi(
      id: widget.awal?.id,
      jenis: _jenis,
      jumlah: jumlah,
      kategori: _kategori,
      catatan: _catatan.text.trim(),
      tanggal: _tanggal,
      rekening: _rekening,
    ));
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final edit = widget.awal?.id != null;
    return Scaffold(
      appBar: AppBar(title: Text(edit ? 'Ubah Transaksi' : 'Tambah Transaksi')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 32),
        children: [
          Muncul(
            indeks: 0,
            child: Container(
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(28),
              ),
              child: Row(
                children: [
                  _tabJenis('pengeluaran', 'Pengeluaran ↓'),
                  _tabJenis('pemasukan', '↑ Pemasukan'),
                ],
              ),
            ),
          ),
          const SizedBox(height: 18),
          Muncul(
            indeks: 1,
            child: TextField(
              controller: _jumlah,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              textAlign: TextAlign.center,
              inputFormatters: const [FormatNominalIndonesia()],
              style: const TextStyle(
                  fontSize: 34, fontWeight: FontWeight.bold),
              decoration: InputDecoration(
                hintText: '0',
                prefixText: 'Rp ',
                helperText: 'Titik ribuan & koma desimal otomatis',
                filled: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 20),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(20),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          if (_jenis == 'pengeluaran') ...[
            const SizedBox(height: 12),
            Muncul(
              indeks: 2,
              child: OutlinedButton.icon(
                onPressed: _scanDiFormulir,
                icon: const Icon(Icons.document_scanner),
                label: const Text('Pindai Struk'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: _hijau,
                  side: const BorderSide(color: _hijau, width: 1.4),
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16)),
                ),
              ),
            ),
          ],
          const SizedBox(height: 20),
          Muncul(
            indeks: 3,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 350),
              switchInCurve: Curves.easeOutCubic,
              transitionBuilder: (child, anim) =>
                  FadeTransition(opacity: anim, child: child),
              child: GridView.builder(
                key: ValueKey(_jenis),
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate:
                    const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  mainAxisSpacing: 16,
                  crossAxisSpacing: 8,
                  childAspectRatio: 0.80,
                ),
                itemCount: _pilihan.length + 1,
                itemBuilder: (_, i) {
                  if (i == _pilihan.length) {
                    return GestureDetector(
                      onTap: () => _dialogPocket(),
                      child: Column(children: [
                        Container(
                          width: 60,
                          height: 60,
                          decoration: BoxDecoration(
                            color: _hijau.withValues(alpha: 0.14),
                            shape: BoxShape.circle,
                            border: Border.all(color: _hijau, width: 2),
                          ),
                          child: const Icon(Icons.add, color: _hijau, size: 30),
                        ),
                        const SizedBox(height: 7),
                        const Text('Tambah Kantong',
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.5)),
                      ]),
                    );
                  }
                  final k = _pilihan[i];
                  final aktif = _kategori == k;
                  final pocketSaya = cariPocket(k, _jenis);
                  return GestureDetector(
                    onTap: () => setState(() => _kategori = k),
                    onLongPress: pocketSaya == null
                        ? null
                        : () => _dialogPocket(pocketSaya),
                    child: AnimatedScale(
                      scale: aktif ? 1.06 : 1.0,
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutBack,
                      child: Column(
                        children: [
                          LingkaranIkonKategori(
                            kategori: k,
                            jenis: _jenis,
                            ukuran: 60,
                            aktif: aktif,
                          ),
                          const SizedBox(height: 7),
                          Text(
                            k == 'Makanan & Minuman' ? 'Makanan' : k,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: aktif
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 16),
          Muncul(
            indeks: 4,
            child: DropdownButtonFormField<String>(
              initialValue: _daftarRekening.any((r) => r.nama == _rekening)
                  ? _rekening
                  : null,
              decoration: const InputDecoration(
                labelText: 'Rekening',
                prefixIcon: Icon(Icons.account_balance_wallet),
              ),
              items: _daftarRekening
                  .map((r) => DropdownMenuItem(
                      value: r.nama, child: Text('${r.nama} • ${r.jenis}')))
                  .toList(),
              onChanged: (v) =>
                  setState(() => _rekening = v ?? _rekening),
            ),
          ),
          const SizedBox(height: 12),
          Muncul(
            indeks: 4,
            child: TextField(
              controller: _catatan,
              decoration: InputDecoration(
                hintText: 'Catatan (Opsional)',
                prefixIcon: const Icon(Icons.edit),
                filled: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Muncul(
            indeks: 5,
            child: OutlinedButton.icon(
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
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
            ),
          ),
          const SizedBox(height: 22),
          Muncul(
            indeks: 6,
            child: FilledButton(
              onPressed: _simpan,
              style: FilledButton.styleFrom(
                backgroundColor: _hijau,
                padding: const EdgeInsets.symmetric(vertical: 17),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(28)),
              ),
              child: const Text('Simpan',
                  style:
                      TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            ),
          ),
          if (edit)
            TextButton(
              onPressed: () async {
                await Db.hapus(widget.awal!.id!);
                if (mounted) Navigator.pop(context, true);
              },
              child: const Text('Hapus transaksi',
                  style: TextStyle(color: _merah)),
            ),
        ],
      ),
    );
  }

  Widget _tabJenis(String jenis, String label) {
    final aktif = _jenis == jenis;
    return Expanded(
      child: GestureDetector(
        onTap: () => setState(() {
          _jenis = jenis;
          if (!_pilihan.contains(_kategori)) _kategori = _pilihan.first;
        }),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            color: aktif ? _hijau : Colors.transparent,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Text(label,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: aktif ? Colors.white : _hijau)),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- scan struk
/// Foto/galeri -> OCR ML Kit resolusi tinggi -> parser Total paling bawah.
/// Hasil selalu masuk formulir konfirmasi, tidak langsung tersimpan.
Future<Transaksi?> scanStruk(BuildContext context) async {
  final sumber = await showModalBottomSheet<ImageSource>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.photo_camera, color: _hijau),
            title: const Text('Foto struk pakai kamera'),
            onTap: () => Navigator.pop(ctx, ImageSource.camera),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library, color: _hijau),
            title: const Text('Pilih dari galeri'),
            onTap: () => Navigator.pop(ctx, ImageSource.gallery),
          ),
        ],
      ),
    ),
  );
  if (sumber == null || !context.mounted) return null;

  final foto = await ImagePicker().pickImage(
    source: sumber,
    maxWidth: 3200,
    maxHeight: 3200,
    imageQuality: 95,
  );
  if (foto == null || !context.mounted) return null;

  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const AlertDialog(
      content: Row(
        children: [
          CircularProgressIndicator(color: _hijau),
          SizedBox(width: 16),
          Expanded(child: Text('Membaca struk…')),
        ],
      ),
    ),
  );

  HasilScan hasil;
  try {
    hasil = await _ocrStruk(File(foto.path));
  } catch (_) {
    hasil = HasilScan();
  }
  if (!context.mounted) return null;
  Navigator.pop(context);
  if (hasil.total <= 0) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
            'Nominal belum terbaca. Foto lebih dekat, struk memenuhi layar, bagian Total terlihat, lalu coba lagi atau isi manual.'),
        duration: Duration(seconds: 5),
      ),
    );
  }

  return Transaksi(
    jenis: 'pengeluaran',
    jumlah: hasil.total,
    kategori: namaKategoriBaru(hasil.kategori),
    catatan: hasil.toko,
    tanggal: hasil.tanggal ?? DateTime.now(),
  );
}

/// Satu baris OCR beserta kotak posisinya.
class _BarisOcr {
  _BarisOcr(this.teks, this.kotak);
  final String teks;
  final Rect kotak;
  double get tengahY => kotak.top + kotak.height / 2;
}

/// Susun ulang baris OCR menurut geometri: label dan angka yang
/// sebaris (tengah vertikal berdekatan) digabung kiri-ke-kanan.
/// Tanpa ini urutan kolom label/angka bisa acak dan total hilang.
String _susunBarisOcr(List<_BarisOcr> baris) {
  if (baris.isEmpty) return '';
  final urut = [...baris]..sort((a, b) => a.tengahY.compareTo(b.tengahY));
  final kelompok = <List<_BarisOcr>>[];
  for (final b in urut) {
    var masuk = false;
    if (kelompok.isNotEmpty) {
      final acuan = kelompok.last.first;
      final toleransi = math.max(acuan.kotak.height, b.kotak.height) * 0.6;
      if ((b.tengahY - acuan.tengahY).abs() <= toleransi) {
        kelompok.last.add(b);
        masuk = true;
      }
    }
    if (!masuk) kelompok.add([b]);
  }
  return kelompok.map((g) {
    g.sort((a, b) => a.kotak.left.compareTo(b.kotak.left));
    return g.map((b) => b.teks).join(' ');
  }).join('\n');
}

Future<String> _ocrSatuGambar(
    TextRecognizer recognizer, String path) async {
  final r = await recognizer.processImage(InputImage.fromFilePath(path));
  final baris = <_BarisOcr>[];
  for (final blok in r.blocks) {
    for (final l in blok.lines) {
      if (l.text.trim().isNotEmpty) baris.add(_BarisOcr(l.text, l.boundingBox));
    }
  }
  return _susunBarisOcr(baris);
}

/// Varian gambar untuk pass tambahan: potong bagian bawah struk
/// (tempat Sub Total/Discount/Total), perbesar, grayscale kontras.
/// Mekanisme umum pra-proses OCR; kode ditulis sendiri.
Future<List<File>> _varianBawahStruk(File berkas) async {
  final hasil = <File>[];
  try {
    final bytes = await berkas.readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final gambar = frame.image;
    final dir = await getTemporaryDirectory();
    for (final fraksi in [0.55, 0.38]) {
      final atas = gambar.height * (1 - fraksi);
      final tinggiPotong = gambar.height * fraksi;
      final skala = math.min(2200 / gambar.width, 2.0);
      final lebarBaru = (gambar.width * skala).round();
      final tinggiBaru = (tinggiPotong * skala).round();
      if (lebarBaru < 200 || tinggiBaru < 100) continue;
      final perekam = ui.PictureRecorder();
      final kanvas = Canvas(perekam);
      final cat = Paint()
        ..filterQuality = FilterQuality.high
        ..colorFilter = const ColorFilter.matrix(<double>[
          0.299, 0.587, 0.114, 0, -28, //
          0.299, 0.587, 0.114, 0, -28, //
          0.299, 0.587, 0.114, 0, -28, //
          0, 0, 0, 1, 0,
        ]);
      kanvas.drawImageRect(
        gambar,
        Rect.fromLTWH(0, atas, gambar.width.toDouble(), tinggiPotong),
        Rect.fromLTWH(0, 0, lebarBaru.toDouble(), tinggiBaru.toDouble()),
        cat,
      );
      final potong =
          await perekam.endRecording().toImage(lebarBaru, tinggiBaru);
      final data = await potong.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) continue;
      final f = File(
          '${dir.path}/gw_struk_${(fraksi * 100).round()}_${DateTime.now().microsecondsSinceEpoch}.png');
      await f.writeAsBytes(data.buffer.asUint8List(), flush: true);
      hasil.add(f);
    }
    gambar.dispose();
  } catch (_) {
    // Varian gagal tidak fatal: pass gambar asli tetap jalan.
  }
  return hasil;
}

/// QRIS dinamis menyimpan nominal di tag EMVCo 54 dan nama
/// merchant di tag 59 (mata uang tag 53 = 360 untuk IDR).
/// QRIS statis tidak punya tag 54 -> nominal memang tidak ada
/// di barcode, harus dari OCR struk / isi manual.
HasilScan? _parseQris(String payload) {
  if (!payload.startsWith('000201')) return null;
  var i = 0;
  String? nominal, merchant, mataUang;
  while (i + 4 <= payload.length) {
    final tag = payload.substring(i, i + 2);
    final panjang = int.tryParse(payload.substring(i + 2, i + 4));
    if (panjang == null || i + 4 + panjang > payload.length) return null;
    final nilai = payload.substring(i + 4, i + 4 + panjang);
    if (tag == '54') nominal = nilai;
    if (tag == '59') merchant = nilai;
    if (tag == '53') mataUang = nilai;
    if (tag == '63') break;
    i += 4 + panjang;
  }
  if (nominal == null || (mataUang != null && mataUang != '360')) {
    return null;
  }
  final angka = double.tryParse(nominal);
  if (angka == null || angka <= 0 || angka > 1000000000000) {
    return null;
  }
  // Verifikasi CRC16 EMVCo (tag 63) bila ada.
  final posCrc = payload.lastIndexOf('6304');
  if (posCrc >= 0 && posCrc + 8 == payload.length) {
    var crc = 0xFFFF;
    for (final b in payload.substring(0, posCrc + 4).codeUnits) {
      crc ^= b << 8;
      for (var k = 0; k < 8; k++) {
        crc = (crc & 0x8000) != 0
            ? ((crc << 1) ^ 0x1021) & 0xFFFF
            : (crc << 1) & 0xFFFF;
      }
    }
    final harap =
        crc.toRadixString(16).toUpperCase().padLeft(4, '0');
    if (payload.substring(posCrc + 4).toUpperCase() != harap) {
      return null;
    }
  }
  return HasilScan()
    ..total = (angka * 100).round() // QRIS bisa berdesimal
    ..skor = 120
    ..metode = 'QRIS dinamis'
    ..toko = merchant ?? '';
}

Future<HasilScan?> _scanBarcodeNominal(File berkas) async {
  final scanner = BarcodeScanner(formats: [BarcodeFormat.qrCode]);
  try {
    final kode =
        await scanner.processImage(InputImage.fromFilePath(berkas.path));
    for (final k in kode) {
      final mentah = k.rawValue;
      if (mentah == null) continue;
      final qris = _parseQris(mentah.trim());
      if (qris != null) return qris;
    }
  } catch (_) {
    // Barcode tidak terbaca: lanjut OCR.
  } finally {
    await scanner.close();
  }
  return null;
}

/// Auto-detect nominal berlapis:
/// 1) QRIS dinamis (nominal persis dari tag 54).
/// 2) OCR gambar asli dengan rekonstruksi baris geometri.
/// 3) OCR crop bawah diperbesar + kontras (2 pass), konsensus
///    antar-pass menaikkan skor kandidat yang sama.
Future<HasilScan> _ocrStruk(File berkas) async {
  final dariQris = await _scanBarcodeNominal(berkas);
  final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
  final varian = <File>[];
  try {
    final kandidat = <HasilScan>[];
    final teksAsli = await _ocrSatuGambar(recognizer, berkas.path);
    kandidat.add(StrukParser.parse(teksAsli));
    // Pass tambahan hanya bila pass asli belum yakin.
    if (kandidat.first.skor < 100) {
      varian.addAll(await _varianBawahStruk(berkas));
      for (final f in varian) {
        final teks = await _ocrSatuGambar(recognizer, f.path);
        if (teks.trim().isNotEmpty) kandidat.add(StrukParser.parse(teks));
      }
    }
    // Konsensus: total yang muncul di >1 pass lebih dipercaya.
    final hitung = <int, int>{};
    for (final k in kandidat) {
      if (k.total > 0) hitung[k.total] = (hitung[k.total] ?? 0) + 1;
    }
    HasilScan? terbaik;
    var skorTerbaik = -1;
    for (final k in kandidat) {
      if (k.total <= 0) continue;
      final skor = k.skor + ((hitung[k.total] ?? 1) - 1) * 15;
      if (skor > skorTerbaik) {
        skorTerbaik = skor;
        terbaik = k;
      }
    }
    final dasar = kandidat.first;
    if (dariQris != null) {
      dariQris
        ..tanggal = dasar.tanggal
        ..kategori = dasar.kategori;
      if (dariQris.toko.isEmpty) dariQris.toko = dasar.toko;
      return dariQris;
    }
    if (terbaik == null) return dasar;
    terbaik
      ..skor = skorTerbaik
      ..metode = 'OCR struk';
    if (terbaik.toko.isEmpty) terbaik.toko = dasar.toko;
    terbaik.tanggal ??= dasar.tanggal;
    terbaik.kategori ??= dasar.kategori;
    return terbaik;
  } finally {
    await recognizer.close();
    for (final f in varian) {
      try {
        await f.delete();
      } catch (_) {}
    }
  }
}
