// src/app/api/students/preview/route.ts
import { NextRequest, NextResponse } from 'next/server';
import { parseStudentFile } from '@/lib/excel/normalizers';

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
    const cleaned = parseStudentFile(buffer);

    return NextResponse.json({
      preview: cleaned.slice(0, 5),
      total: cleaned.length,
    });

  } catch (error: any) {
    console.error('Preview error:', error);
    return NextResponse.json(
      { error: error instanceof Error ? error.message : 'Failed to preview file' },
      { status: 500 }
    );
  }
}