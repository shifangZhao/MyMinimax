import 'package:sqflite/sqflite.dart';

import '../../../core/storage/database_helper.dart';
import '../domain/python_script.dart';

class PythonScriptRepository {
  PythonScriptRepository({DatabaseHelper? db}) : _db = db ?? DatabaseHelper();

  final DatabaseHelper _db;

  Future<List<PythonScript>> listScripts() async {
    final db = await _db.database;
    final rows = await db.query('python_scripts', orderBy: 'updated_at DESC');
    return rows.map(PythonScript.fromDb).toList();
  }

  Future<PythonScript?> getScript(String id) async {
    final db = await _db.database;
    final rows = await db.query(
      'python_scripts',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : PythonScript.fromDb(rows.first);
  }

  Future<void> save(PythonScript script) async {
    final db = await _db.database;
    await db.insert(
      'python_scripts',
      script.toDb(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> delete(String id) async {
    final db = await _db.database;
    await db.delete('python_scripts', where: 'id = ?', whereArgs: [id]);
    await db.delete('python_script_runs', where: 'script_id = ?', whereArgs: [id]);
  }

  Future<void> addRun(PythonScriptRun run) async {
    final db = await _db.database;
    await db.insert(
      'python_script_runs',
      run.toDb(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<PythonScriptRun>> listRuns(String scriptId, {int limit = 20}) async {
    final db = await _db.database;
    final rows = await db.query(
      'python_script_runs',
      where: 'script_id = ?',
      whereArgs: [scriptId],
      orderBy: 'started_at DESC',
      limit: limit,
    );
    return rows.map(PythonScriptRun.fromDb).toList();
  }
}
