// src/lib/excel/normalizers.ts
import * as XLSX from 'xlsx';

// ============================
// PHONE NORMALIZER
// ============================

export function normalizePhone(value: unknown): string {
  if (value === null || value === undefined) return '';
  const digits = String(value).replace(/\D/g, '');
  if (!digits) return '';
  // 10-digit without leading 0 → add 0 (BD mobile)
  if (digits.length === 10 && !digits.startsWith('0')) return `0${digits}`;
  return digits;
}

// ============================
// DATE NORMALIZER
// ============================

export function parseDateValue(value: unknown): string {
  if (value === null || value === undefined || value === '') return '';

  // Excel serial number (1900 date system)
  if (typeof value === 'number' && Number.isFinite(value)) {
    const utcMs = Math.round((value - 25569) * 86400 * 1000);
    return new Date(utcMs).toISOString().split('T')[0];
  }

  const s = String(value).trim();

  // YYYY-MM-DD (already ISO)
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;

  // DD-MM-YYYY (Bangladesh standard)
  if (/^\d{2}-\d{2}-\d{4}$/.test(s)) {
    const [dd, mm, yyyy] = s.split('-');
    return `${yyyy}-${mm}-${dd}`;
  }

  // D/M/YYYY or M/D/YYYY — heuristic: if first > 12, it's DD/MM; else assume M/D
  if (/^\d{1,2}\/\d{1,2}\/\d{4}$/.test(s)) {
    const [p1, p2, yyyy] = s.split('/');
    const n1 = Number(p1);
    const month = n1 > 12 ? p2 : p1;
    const day   = n1 > 12 ? p1 : p2;
    return `${yyyy}-${month.padStart(2, '0')}-${day.padStart(2, '0')}`;
  }

  // Fallback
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

export function mapColumnNames(row: Record<string, any>): Record<string, any> {
  const mapped: Record<string, any> = {};
  for (const [key, value] of Object.entries(row)) {
    const mappedKey = COLUMN_MAP[String(key).trim()] || String(key).trim();
    mapped[mappedKey] = value;
  }

  // Normalize after mapping
  mapped.dob = parseDateValue(mapped.dob);
  mapped.contact = normalizePhone(mapped.contact);

  if (mapped.fathers_contact !== undefined) mapped.fathers_contact = normalizePhone(mapped.fathers_contact);
  if (mapped.mothers_contact !== undefined) mapped.mothers_contact = normalizePhone(mapped.mothers_contact);
  if (mapped.whatsapp !== undefined)         mapped.whatsapp         = normalizePhone(mapped.whatsapp);

  // Force stringification of numeric IDs/rolls
  for (const k of ['class_roll', 'birth_cert_no', 'father_nid_no', 'mother_nid_no']) {
    if (mapped[k] !== undefined && mapped[k] !== null && mapped[k] !== '') {
      mapped[k] = String(mapped[k]).trim();
    }
  }

  return mapped;
}

// ============================
// FILE PARSER (shared)
// ============================

export function parseStudentFile(buffer: Buffer): Record<string, any>[] {
  const workbook = XLSX.read(buffer, { type: 'buffer', codepage: 65001 });
  const sheetName = workbook.SheetNames[0];
  const worksheet = workbook.Sheets[sheetName];

  // raw:false → formatted strings (fixes Number-vs-String at source)
  const jsonData = XLSX.utils.sheet_to_json<Record<string, any>>(worksheet, {
    defval: '',
    raw: false,
  });

  return jsonData
    .filter((row) => Object.values(row).some((v) => String(v ?? '').trim() !== ''))
    .map(mapColumnNames);
}