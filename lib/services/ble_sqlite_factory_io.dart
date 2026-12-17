import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DatabaseFactory databaseFactoryForDesktop() {
  sqfliteFfiInit();
  return databaseFactoryFfi;
}
