// src/app/layout.tsx
import type { Metadata, Viewport } from "next";
import { Inter, Poppins, Noto_Sans_Bengali } from "next/font/google";
import "./globals.css";
import { TooltipProvider } from "@/components/ui/tooltip";
import { Providers } from "@/providers/query-provider";
import { Toaster } from "sonner";
import { createClient } from "@/lib/supabase/server";

// ইংরেজি বডি টেক্সট
const inter = Inter({
  subsets: ["latin"],
  variable: "--font-inter",
  display: "swap",
});

// হেডিং
const poppins = Poppins({
  subsets: ["latin"],
  variable: "--font-poppins",
  weight: ["400", "500", "600", "700"],
  display: "swap",
});

// বাংলা ফন্ট — Inter/Poppins-এ বাংলা গ্লিফ নেই, তাই বাংলা অক্ষর এটাতে যায়
const bengali = Noto_Sans_Bengali({
  subsets: ["bengali", "latin"],
  variable: "--font-bengali",
  weight: ["400", "500", "600", "700"],
  display: "swap",
});

// Re-fetch metadata every 60 seconds
export const revalidate = 60;

// PWA-সংক্রান্ত মেটা (আগে হাতে <head>-এ লেখা ছিল)
const pwaMeta: Pick<Metadata, "manifest" | "appleWebApp"> = {
  manifest: "/manifest.json",
  appleWebApp: {
    capable: true,
    title: "KinderERP",
    statusBarStyle: "black-translucent",
  },
};

// ─── Dynamic metadata from Supabase ──────────────────────────
export async function generateMetadata(): Promise<Metadata> {
  let title = "KinderERP - Kindergarten Management System";
  let description = "A comprehensive, free and open-source ERP system";
  let favicon: string | undefined;
  let keywords: string | undefined;

  try {
    const supabase = await createClient();

    const [landingRes, schoolRes] = await Promise.all([
      supabase
        .from("landing_settings")
        .select("meta_title, meta_description, meta_keywords, favicon_url")
        .eq("id", 1)
        .maybeSingle(),
      supabase
        .from("school_settings")
        .select("school_name, school_logo")
        .limit(1)
        .maybeSingle(),
    ]);

    if (landingRes.error) {
      console.warn("[metadata] landing_settings fetch failed:", landingRes.error.message);
    }
    if (schoolRes.error) {
      console.warn("[metadata] school_settings fetch failed:", schoolRes.error.message);
    }

    const landing = landingRes.data;
    const school = schoolRes.data;

    const schoolName = school?.school_name ? String(school.school_name).trim() : "";
    const metaTitle = landing?.meta_title ? String(landing.meta_title).trim() : "";
    const metaDesc = landing?.meta_description ? String(landing.meta_description).trim() : "";

    if (metaTitle) title = metaTitle;
    else if (schoolName) title = `${schoolName} - KinderERP`;

    if (metaDesc) description = metaDesc;

    keywords = landing?.meta_keywords || undefined;
    favicon = landing?.favicon_url || school?.school_logo || undefined;

    return {
      title,
      description,
      keywords,
      ...pwaMeta,
      icons: {
        icon: favicon ? [{ url: favicon }] : undefined,
        apple: favicon || "/icons/icon-192x192.png",
      },
      openGraph: {
        title,
        description,
        images: favicon ? [favicon] : undefined,
      },
    };
  } catch (err) {
    console.warn("[metadata] unexpected error:", err);
  }

  return {
    title,
    description,
    ...pwaMeta,
    icons: { apple: "/icons/icon-192x192.png" },
  };
}

export const viewport: Viewport = {
  width: "device-width",
  initialScale: 1,
  viewportFit: "cover",
  themeColor: "#4f46e5",
};

export default function RootLayout({
  children,
}: Readonly<{
  children: React.ReactNode;
}>) {
  return (
    // ফন্ট ভ্যারিয়েবল অবশ্যই <html>-এ বসাতে হবে, <body>-তে নয়।
    // নইলে globals.css-এর :root-লেভেল --font-sans ভ্যারিয়েবল ফন্ট খুঁজে পায় না।
    <html
      lang="bn"
      className={`${inter.variable} ${poppins.variable} ${bengali.variable}`}
      suppressHydrationWarning
    >
      <body
        className="font-sans antialiased bg-background text-foreground"
        suppressHydrationWarning
      >
        <Providers>
          <TooltipProvider>
            {children}
            <Toaster position="top-right" richColors closeButton theme="system" />
          </TooltipProvider>
        </Providers>
      </body>
    </html>
  );
}