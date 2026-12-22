// src/lib/excel/normalizers.ts
import * as XLSX from 'xlsx';

// ============================
// PHONE NORMALIZER
// ============================

export function normalizePhone(value: unknown): string {
  if (value === null || value === undefined) return '';
  const digits = String(value).replace(/\D/g, '');
  if (!digits) return '';
  if (digits.length === 10 && !digits.startsWith('0')) return `0${digits}`;
  return digits;
}

// ============================
// DATE NORMALIZER
// ============================

export function parseDateValue(value: unknown): string {
  if (value === null || value === undefined || value === '') return '';

  if (typeof value === 'number' && Number.isFinite(value)) {
    const utcMs = Math.round((value - 25569) * 86400 * 1000);
    return new Date(utcMs).toISOString().split('T')[0];
  }

  const s = String(value).trim();

  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;

  if (/^\d{2}-\d{2}-\d{4}$/.test(s)) {
    const [dd, mm, yyyy] = s.split('-');
    return `${yyyy}-${mm}-${dd}`;
  }

  if (/^\d{1,2}\/\d{1,2}\/\d{4}$/.test(s)) {
    const [p1, p2, yyyy] = s.split('/');
    const n1 = Number(p1);
    const month = n1 > 12 ? p2 : p1;
    const day   = n1 > 12 ? p1 : p2;
    return `${yyyy}-${month.padStart(2, '0')}-${day.padStart(2, '0')}`;
  }

  const date = new Date(s);
  return Number.isNaN(date.getTime()) ? '' : date.toISOString().split('T')[0];
}

// ============================
// COLUMN MAPPER
// ============================

const COLUMN_MAP: Record<string, string> = {
  'Name': 'name',
  'Name (Bangla)': 'name_bn',
  "Father's Name": 'father_name',
  'Father Name': 'father_name',
  "Father's Name (Bangla)": 'father_name_bn',
  "Mother's Name": 'mother_name',
  'Mother Name': 'mother_name',
  "Mother's Name (Bangla)": 'mother_name_bn',
  'Date of Birth': 'dob',
  'dob': 'dob',
  'Gender': 'gender',
  'Blood Group': 'blood_group',
  'Contact Number': 'contact',
  'District': 'district',
  'Police Station': 'police_station',
  'Post Office': 'post_office',
  'Village': 'village',
  'Class': 'class_name',
  'Section': 'section_name',
  'Class Roll': 'class_roll',
  "Father's Contact": 'fathers_contact',
  "Mother's Contact": 'mothers_contact',
  'Email': 'email',
  'WhatsApp': 'whatsapp',
  'Birth Certificate No': 'birth_cert_no',
  "Father's NID": 'father_nid_no',
  "Mother's NID": 'mother_nid_no',
};

/**
 * Aggressively clean a column key:
 * - Strip UTF-8 BOM (\uFEFF)
 * - Strip zero-width chars
 * - Strip Latin-1 misinterpretation of UTF-8 BOM ("ï»¿")
 * - Strip surrounding whitespace
 */
function cleanColumnKey(key: string): string {
  return String(key)
    .replace(/\uFEFF/g, '')                    // BOM
    .replace(/[\u200B-\u200D\u2060]/g, '')     // zero-width chars
    .replace(/^ï»¿/, '')                        // Latin-1 misinterp of UTF-8 BOM
    .replace(/^\s+|\s+$/g, '');                // trim
}

export function mapColumnNames(row: Record<string, any>): Record<string, any> {
  const mapped: Record<string, any> = {};
  for (const [key, value] of Object.entries(row)) {
    const cleanKey = cleanColumnKey(key);
    const mappedKey = COLUMN_MAP[cleanKey] || cleanKey;
    mapped[mappedKey] = value;
  }

  // Normalize after mapping
  mapped.dob = parseDateValue(mapped.dob);
  mapped.contact = normalizePhone(mapped.contact);

  if (mapped.fathers_contact !== undefined) mapped.fathers_contact = normalizePhone(mapped.fathers_contact);
  if (mapped.mothers_contact !== undefined) mapped.mothers_contact = normalizePhone(mapped.mothers_contact);
  if (mapped.whatsapp !== undefined)         mapped.whatsapp         = normalizePhone(mapped.whatsapp);

  for (const k of ['class_roll', 'birth_cert_no', 'father_nid_no', 'mother_nid_no']) {
    if (mapped[k] !== undefined && mapped[k] !== null && mapped[k] !== '') {
      mapped[k] = String(mapped[k]).trim();
    }
  }

  return mapped;
}

// ============================
// FILE PARSER (with encoding detection)
// ============================

/**
 * Detect if buffer is a binary Excel format (XLSX/XLS) via magic bytes.
 */
function isBinaryExcel(buffer: Buffer): boolean {
  if (buffer.length < 4) return false;
  // XLSX: ZIP signature "PK"
  const isZip = buffer[0] === 0x50 && buffer[1] === 0x4B;
  // XLS: OLE2 signature D0 CF 11 E0
  const isOle2 = buffer[0] === 0xD0 && buffer[1] === 0xCF && buffer[2] === 0x11 && buffer[3] === 0xE0;
  return isZip || isOle2;
}

/**
 * Decode CSV buffer with encoding fallback:
 * 1. Try UTF-8 (strip BOM)
 * 2. If UTF-8 has replacement chars (\uFFFD), try Latin-1/Windows-1252
 */
function decodeCsvBuffer(buffer: Buffer): string {
  // Try UTF-8 first
  let text = buffer.toString('utf-8');

  // Strip UTF-8 BOM
  if (text.charCodeAt(0) === 0xFEFF) {
    text = text.slice(1);
  }

  // If there are replacement chars, UTF-8 decoding failed → try Latin-1
  if (text.includes('\uFFFD')) {
    const latin1 = buffer.toString('latin1');
    // Strip misinterp BOM if present
    const cleaned = latin1.startsWith('ï»¿') ? latin1.slice(3) : latin1;
    // Use Latin-1 if it has fewer replacement chars
    if (cleaned.split('\uFFFD').length < text.split('\uFFFD').length) {
      text = cleaned;
    }
  }

  return text;
}

export function parseStudentFile(buffer: Buffer): Record<string, any>[] {
  let jsonData: Record<string, any>[];

  if (isBinaryExcel(buffer)) {
    // XLSX / XLS — pass buffer directly
    const workbook = XLSX.read(buffer, { type: 'buffer', codepage: 65001 });
    const worksheet = workbook.Sheets[workbook.SheetNames[0]];
    jsonData = XLSX.utils.sheet_to_json<Record<string, any>>(worksheet, {
      defval: '',
      raw: false,
    });
  } else {
    // CSV (or text-based) — decode manually, then pass string
    const csvText = decodeCsvBuffer(buffer);
    const workbook = XLSX.read(csvText, { type: 'string' });
    const worksheet = workbook.Sheets[workbook.SheetNames[0]];
    jsonData = XLSX.utils.sheet_to_json<Record<string, any>>(worksheet, {
      defval: '',
      raw: false,
    });
  }

  return jsonData
    .filter((row) => Object.values(row).some((v) => String(v ?? '').trim() !== ''))
    .map(mapColumnNames);
}