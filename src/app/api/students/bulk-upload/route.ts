// src/app/api/students/bulk-upload/route.ts
import { NextRequest, NextResponse } from 'next/server';
import { createClient } from '@/lib/supabase/server';
import { z } from 'zod';
import { parseStudentFile } from '@/lib/excel/normalizers';

// ============================
// ZOD HELPERS
// ============================

const optionalString = z.preprocess(
  (val) => {
    if (val === null || val === undefined) return undefined;
    const s = String(val).trim();
    return s === '' ? undefined : s;
  },
  z.string().optional()
);

const optionalEmail = z.preprocess(
  (val) => {
    if (val === null || val === undefined) return undefined;
    const s = String(val).trim().toLowerCase();
    return s === '' ? undefined : s;
  },
  z.string().email('Invalid email address').optional()
);

// ============================
// VALIDATION SCHEMA
// ============================

const BulkUploadSchema = z.object({
  students: z.array(z.object({
    name: z.string().min(2, 'Name is required'),
    father_name: z.string().min(2, "Father's name is required"),
    mother_name: z.string().min(2, "Mother's name is required"),
    dob: z.string().min(1, 'Date of birth is required'),
    gender: z.string().min(1, 'Gender is required'),
    contact: z.string().min(11, 'Valid contact number (11 digits) is required'),
    class_name: z.string().min(1, 'Class is required'),
    section_name: z.string().min(1, 'Section is required'),
    name_bn: optionalString,
    father_name_bn: optionalString,
    mother_name_bn: optionalString,
    birth_cert_no: optionalString,
    blood_group: optionalString,
    particular_disease: optionalString,
    village: optionalString,
    post_office: optionalString,
    police_station: optionalString,
    district: optionalString,
    class_roll: optionalString,
    fathers_contact: optionalString,
    mothers_contact: optionalString,
    email: optionalEmail,
    whatsapp: optionalString,
    father_nid_no: optionalString,
    mother_nid_no: optionalString,
  })).min(1, 'No students data found'),
});

// ============================
// ROUTE HANDLER
// ============================

export async function POST(request: NextRequest) {
  try {
    const formData = await request.formData();
    const file = formData.get('file') as File | null;

    if (!file) {
      return NextResponse.json({ error: 'No file uploaded' }, { status: 400 });
    }

    const ext = file.name.split('.').pop()?.toLowerCase();
    if (!['xlsx', 'xls', 'csv'].includes(ext || '')) {
      return NextResponse.json(
        { error: 'Invalid file type. Please upload Excel or CSV file.' },
        { status: 400 }
      );
    }

    const buffer = Buffer.from(await file.arrayBuffer());
    const parsedData = parseStudentFile(buffer);

    if (parsedData.length === 0) {
      return NextResponse.json({ error: 'No data found in file' }, { status: 400 });
    }

    const validationResult = BulkUploadSchema.safeParse({ students: parsedData });
    if (!validationResult.success) {
      return NextResponse.json({
        error: 'Validation failed',
        total: parsedData.length,
        details: validationResult.error.issues.map((e) => ({
          field: e.path.join('.'),
          message: e.message,
        })),
      }, { status: 400 });
    }

    const validStudents = validationResult.data.students;
    const chunkSize = 100;
    const supabase = await createClient();

    let totalImported = 0;
    let totalFailed = 0;
    let allErrors: string[] = [];

    for (let i = 0; i < validStudents.length; i += chunkSize) {
      const chunk = validStudents.slice(i, i + chunkSize);
      const { data, error } = await supabase.rpc('bulk_upload_students', {
        students_data: chunk,
      });

      if (error) {
        allErrors.push(`Chunk ${Math.floor(i / chunkSize) + 1}: ${error.message}`);
        totalFailed += chunk.length;
      } else {
        totalImported += data?.imported || 0;
        totalFailed += data?.failed || 0;
        if (Array.isArray(data?.errors) && data.errors.length > 0) {
          allErrors = allErrors.concat(data.errors);
        }
      }
    }

    return NextResponse.json({
      success: totalImported > 0,
      total: validStudents.length,
      imported: totalImported,
      failed: totalFailed,
      errors: allErrors.slice(0, 50),
      message: `${totalImported} students imported, ${totalFailed} failed`,
    });

  } catch (error: any) {
    console.error('Bulk upload error:', error);
    return NextResponse.json({
      error: error instanceof Error ? error.message : 'An unexpected error occurred',
    }, { status: 500 });
  }
}