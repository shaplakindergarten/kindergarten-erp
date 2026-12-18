// app/page.tsx
import Link from "next/link";
import { redirect } from "next/navigation";
import Image from "next/image";
import {
  Home, BookOpen, Download, Users, GraduationCap, Image as ImageIcon, Phone,
  UserCheck, Monitor, Shield, Heart, Trophy, MapPin, Mail, Target, FileText,
  LogIn, Megaphone, User, Pin, CheckCircle2, Award, School, Library,
  Sparkles, Star, Music, Palette, Calculator, Globe,
  type LucideIcon,
} from "lucide-react";
import { createClient } from "@/lib/supabase/server";

// ─── Types ────────────────────────────────────────────────────
type Row = Record<string, unknown>;
type ColorKey =
  | "blue" | "emerald" | "amber" | "rose" | "purple"
  | "cyan" | "indigo" | "teal" | "slate";

// ─── Lucide icon whitelist ────────────────────────────────────
const ICON_MAP: Record<string, LucideIcon> = {
  Monitor, Shield, BookOpen, Users, Heart, Trophy, Sparkles, Star,
  Music, Palette, Calculator, Globe, GraduationCap, Award, School,
  FileText, Download, ImageIcon, Target, CheckCircle2,
};
const getIcon = (name: string | null | undefined): LucideIcon =>
  (name && ICON_MAP[name]) || Sparkles;

// ─── Helpers ──────────────────────────────────────────────────
const first = (row: Row | null | undefined, keys: string[], fallback = ""): string => {
  if (!row) return fallback;
  for (const key of keys) {
    const v = row[key];
    if (v !== null && v !== undefined && String(v).trim() !== "") return String(v);
  }
  return fallback;
};
const arr = (v: unknown): string[] =>
  Array.isArray(v) ? v.map(String).filter(Boolean) : [];

// ─── Safe theme map (Tailwind DB-class purge fix) ────────────
// DB থেকে আসা ক্লাস (যেমন "bg-emerald-500") Tailwind build-এ purge হয়ে যায়।
// এখানে শুধু রঙের "নাম" বের করে statically defined ক্লাসে ম্যাপ করি।
const COLOR_KEYS: ColorKey[] = [
  "blue", "emerald", "amber", "rose", "purple", "cyan", "indigo", "teal", "slate",
];
function pickColor(input: string | null | undefined): ColorKey {
  const s = String(input ?? "").toLowerCase();
  for (const k of COLOR_KEYS) if (s.includes(k)) return k;
  return "blue";
}

const FEATURE_BG: Record<ColorKey, string> = {
  blue: "bg-blue-600", emerald: "bg-emerald-500", amber: "bg-amber-500",
  rose: "bg-rose-500", purple: "bg-purple-600", cyan: "bg-cyan-600",
  indigo: "bg-indigo-600", teal: "bg-teal-600", slate: "bg-slate-600",
};
const DL_CARD_BG: Record<ColorKey, string> = {
  blue: "bg-blue-50 dark:bg-blue-950/30",
  emerald: "bg-emerald-50 dark:bg-emerald-950/30",
  amber: "bg-amber-50 dark:bg-amber-950/30",
  rose: "bg-rose-50 dark:bg-rose-950/30",
  purple: "bg-purple-50 dark:bg-purple-950/30",
  cyan: "bg-cyan-50 dark:bg-cyan-950/30",
  indigo: "bg-indigo-50 dark:bg-indigo-950/30",
  teal: "bg-teal-50 dark:bg-teal-950/30",
  slate: "bg-slate-50 dark:bg-slate-900",
};
const DL_CARD_BORDER: Record<ColorKey, string> = {
  blue: "border-blue-200 dark:border-blue-900",
  emerald: "border-emerald-200 dark:border-emerald-900",
  amber: "border-amber-200 dark:border-amber-900",
  rose: "border-rose-200 dark:border-rose-900",
  purple: "border-purple-200 dark:border-purple-900",
  cyan: "border-cyan-200 dark:border-cyan-900",
  indigo: "border-indigo-200 dark:border-indigo-900",
  teal: "border-teal-200 dark:border-teal-900",
  slate: "border-slate-200 dark:border-slate-800",
};
const DL_ICON_TEXT: Record<ColorKey, string> = {
  blue: "text-blue-600 dark:text-blue-400",
  emerald: "text-emerald-600 dark:text-emerald-400",
  amber: "text-amber-600 dark:text-amber-400",
  rose: "text-rose-600 dark:text-rose-400",
  purple: "text-purple-600 dark:text-purple-400",
  cyan: "text-cyan-600 dark:text-cyan-400",
  indigo: "text-indigo-600 dark:text-indigo-400",
  teal: "text-teal-600 dark:text-teal-400",
  slate: "text-slate-600 dark:text-slate-400",
};
const DL_BTN_BG: Record<ColorKey, string> = {
  blue: "bg-blue-600 hover:bg-blue-700",
  emerald: "bg-emerald-600 hover:bg-emerald-700",
  amber: "bg-amber-600 hover:bg-amber-700",
  rose: "bg-rose-600 hover:bg-rose-700",
  purple: "bg-purple-600 hover:bg-purple-700",
  cyan: "bg-cyan-600 hover:bg-cyan-700",
  indigo: "bg-indigo-600 hover:bg-indigo-700",
  teal: "bg-teal-600 hover:bg-teal-700",
  slate: "bg-slate-600 hover:bg-slate-700",
};

// ─── Safe Image (fill placeholder fixed) ──────────────────────
function SafeImage({
  src, alt, fill, className, sizes, priority,
}: {
  src?: string | null;
  alt: string;
  fill?: boolean;
  className?: string;
  sizes?: string;
  priority?: boolean;
}) {
  if (!src) {
    return (
      <div
        role="img"
        aria-label={alt}
        className={`${fill ? "absolute inset-0" : ""} ${className ?? ""} flex items-center justify-center bg-slate-200 dark:bg-slate-800 text-slate-400`}
      >
        <ImageIcon className="w-1/3 h-1/3 opacity-40" aria-hidden="true" />
      </div>
    );
  }
  return (
    <Image
      src={src}
      alt={alt}
      fill={fill}
      width={fill ? undefined : 100}
      height={fill ? undefined : 100}
      sizes={sizes}
      priority={priority}
      className={className}
    />
  );
}

// ─── Focus ring utility ───────────────────────────────────────
const focusRing =
  "focus:outline-none focus-visible:ring-2 focus-visible:ring-offset-2 focus-visible:ring-blue-500 focus-visible:ring-offset-white dark:focus-visible:ring-offset-slate-900";
const focusRingWhite =
  "focus:outline-none focus-visible:ring-2 focus-visible:ring-offset-2 focus-visible:ring-white/80 focus-visible:ring-offset-[#0a4d8c] rounded";

export default async function HomePage() {
  const supabase = await createClient();

  // NOTE: supabase.auth.getUser() cookies পড়ে, তাই এই পেজ inherently dynamic।
  // Caching চাইলে auth চেক middleware-এ সরাতে হবে (এখানে ঐচ্ছিক)।
  const { data: { user } } = await supabase.auth.getUser();
  if (user) redirect("/dashboard");

  const [
    landingRes, schoolRes, noticesRes, classesRes, staffRes,
    featuresRes, downloadsRes, galleryRes, committeeRes,
  ] = await Promise.all([
    supabase.from("landing_settings").select("*").eq("id", 1).maybeSingle(),
    supabase.from("school_settings")
      .select("school_name, school_address, school_phone, school_email, school_logo")
      .limit(1).maybeSingle(),
    supabase.from("notices")
      .select("id, title, content, created_at, type")
      .order("created_at", { ascending: false }).limit(5),
    supabase.from("classes").select("*").order("numeric_order", { ascending: true }),
    supabase.from("staff").select("*").neq("status", "resigned").limit(20),
    supabase.from("school_features").select("*")
      .eq("is_active", true).order("display_order", { ascending: true }),
    supabase.from("download_items").select("*")
      .eq("is_active", true).order("display_order", { ascending: true }),
    supabase.from("gallery_images").select("*")
      .eq("is_active", true).order("display_order", { ascending: true }).limit(6),
    supabase.from("landing_committee").select("*")
      .eq("is_active", true).order("display_order", { ascending: true }),
  ]);

  // ─── Mapping ────────────────────────────────────────────────
  const landing = (landingRes.data ?? {}) as Row;
  const school = (schoolRes.data ?? {}) as Row;

  const schoolName = first(school, ["school_name"], "KinderERP School");
  const schoolAddress = first(school, ["school_address"], "");
  const schoolPhone = first(school, ["school_phone"], "");
  const schoolEmail = first(school, ["school_email"], "");
  const schoolLogo = first(school, ["school_logo"], "");

  const heroImagesFromArray = arr(landing.hero_images);
  const heroImages = [
    heroImagesFromArray[0] || first(landing, ["hero_image_url_1", "hero_image_url"], ""),
    heroImagesFromArray[1] || first(landing, ["hero_image_url_2"], ""),
    heroImagesFromArray[2] || first(landing, ["hero_image_url_3"], ""),
    heroImagesFromArray[3] || first(landing, ["hero_image_url_4"], ""),
  ];

  const heroCaption = first(landing, ["hero_caption"], "");
  const footerText = first(landing, ["footer_text"], "All rights reserved.");
  const goals = arr(landing.goals);
  const targets = arr(landing.targets);

  const director = {
    name: first(landing, ["director_name"], ""),
    title: first(landing, ["director_title"], ""),
    quote: first(landing, ["director_quote"], ""),
    photo: first(landing, ["director_photo_url"], ""),
  };
  const headTeacher = {
    name: first(landing, ["head_teacher_name"], ""),
    title: first(landing, ["head_teacher_title"], ""),
    quote: first(landing, ["head_teacher_quote"], ""),
    photo: first(landing, ["head_teacher_photo_url"], ""),
  };

  const mediumTitle = first(landing, ["medium_title"], "বাংলা মাধ্যম");
  const mediumSubtitle = first(landing, ["medium_subtitle"], "");
  const mediumQuote = first(landing, ["medium_quote"], "");

  // Classes (statically-safe palette)
  const CLASS_PALETTE = [
    "bg-sky-100 dark:bg-sky-900/40 text-sky-800 dark:text-sky-200 border-sky-300 dark:border-sky-800",
    "bg-emerald-100 dark:bg-emerald-900/40 text-emerald-800 dark:text-emerald-200 border-emerald-300 dark:border-emerald-800",
    "bg-amber-100 dark:bg-amber-900/40 text-amber-800 dark:text-amber-200 border-amber-300 dark:border-amber-800",
    "bg-rose-100 dark:bg-rose-900/40 text-rose-800 dark:text-rose-200 border-rose-300 dark:border-rose-800",
    "bg-purple-100 dark:bg-purple-900/40 text-purple-800 dark:text-purple-200 border-purple-300 dark:border-purple-800",
    "bg-cyan-100 dark:bg-cyan-900/40 text-cyan-800 dark:text-cyan-200 border-cyan-300 dark:border-cyan-800",
  ];
  const classList = (classesRes.data || []).map((c, idx: number) => {
    const row = c as Row;
    return {
      name: first(row, ["name", "class_name"], ""),
      age: first(row, ["age_group", "section"], ""),
      bg: CLASS_PALETTE[idx % CLASS_PALETTE.length],
    };
  });

  const staffList = (staffRes.data || []).map((s, idx: number) => {
    const row = s as Row;
    return {
      sl: idx + 1,
      name: first(row, ["name", "full_name"], ""),
      role: first(row, ["designation", "role"], ""),
      phone: first(row, ["phone", "mobile", "contact"], ""),
      photo: first(row, ["photo_url", "photo", "avatar_url"], ""),
    };
  });

  const committeeList = (committeeRes.data || []).map((c, idx: number) => {
    const row = c as Row;
    return {
      sl: idx + 1,
      name: first(row, ["name"], ""),
      role: first(row, ["role"], ""),
      phone: first(row, ["phone"], ""),
      photo: first(row, ["photo_url"], ""),
    };
  });

  const features = (featuresRes.data || []).map((f) => {
    const row = f as Row;
    return {
      icon: getIcon(first(row, ["icon_name"], "")),
      title: first(row, ["title"], ""),
      desc: first(row, ["description"], ""),
      color: FEATURE_BG[pickColor(first(row, ["color_class"], ""))],
    };
  });

  const downloadItems = (downloadsRes.data || []).map((d) => {
    const row = d as Row;
    return {
      name: first(row, ["title"], ""),
      tag: first(row, ["subtitle"], ""),
      iconColor: DL_ICON_TEXT[pickColor(first(row, ["icon_color"], ""))],
      cardBg: DL_CARD_BG[pickColor(first(row, ["card_bg"], ""))],
      cardBorder: DL_CARD_BORDER[pickColor(first(row, ["card_border"], ""))],
      btnBg: DL_BTN_BG[pickColor(first(row, ["button_bg"], ""))],
      url: first(row, ["file_url"], ""),
    };
  });

  const galleryImages = (galleryRes.data || [])
    .map((g) => first(g as Row, ["image_url"], ""))
    .filter(Boolean);

  const noticeList = (noticesRes.data || []).map((n, idx: number) => {
    const row = n as Row;
    return {
      id: first(row, ["id"], String(idx)),
      title: first(row, ["title"], ""),
      createdAt: first(row, ["created_at"], ""),
    };
  });

  return (
    <div className="min-h-screen bg-slate-50 dark:bg-slate-900 text-slate-800 dark:text-slate-100 font-sans transition-colors duration-200">

      {/* ═══════════ HEADER ═══════════ */}
      <header className="bg-gradient-to-r from-[#0a4d8c] via-[#0d5ca8] to-[#0a4d8c] text-white">
        <div className="max-w-7xl mx-auto px-4 py-2.5">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2.5">
              <div className="relative w-10 h-10 md:w-12 md:h-12 rounded-full border-2 border-white/40 bg-white flex items-center justify-center overflow-hidden shrink-0 shadow-lg">
                {schoolLogo ? (
                  <Image src={schoolLogo} alt={`${schoolName} লোগো`} fill className="object-cover" sizes="48px" />
                ) : (
                  <GraduationCap className="w-6 h-6 text-[#0a4d8c]" aria-hidden="true" />
                )}
              </div>
              <div>
                <h1 className="text-base md:text-lg font-bold text-white tracking-tight leading-tight">{schoolName}</h1>
                <p className="text-xs font-medium text-blue-100 flex items-center gap-1.5 leading-tight">
                  <MapPin className="w-3.5 h-3.5 text-emerald-300 shrink-0" aria-hidden="true" />
                  <span>{schoolAddress}</span>
                </p>
              </div>
            </div>

            <div className="hidden lg:flex items-center gap-4 text-xs text-blue-50">
              {schoolPhone && (
                <div className="flex items-center gap-1.5">
                  <Phone className="w-4 h-4 text-emerald-300" aria-hidden="true" />
                  <span>{schoolPhone}</span>
                </div>
              )}
              {schoolEmail && (
                <div className="flex items-center gap-1.5">
                  <Mail className="w-4 h-4 text-emerald-300" aria-hidden="true" />
                  <span>{schoolEmail}</span>
                </div>
              )}
            </div>

            <div className="flex items-center gap-2">
              <Link
                href="/admission"
                aria-label="অনলাইন ভর্তি ফর্ম"
                className={`flex items-center gap-1.5 bg-emerald-500 hover:bg-emerald-600 text-white font-bold px-3 py-1.5 rounded-md text-xs transition shadow-md ${focusRingWhite}`}
              >
                <UserCheck className="w-3.5 h-3.5" aria-hidden="true" /> অনলাইন ভর্তি
              </Link>
              <Link
                href="/login"
                aria-label="লগইন করুন"
                className={`flex items-center gap-1.5 bg-amber-500 hover:bg-amber-600 text-slate-900 font-bold px-3 py-1.5 rounded-md text-xs transition shadow-md ${focusRingWhite}`}
              >
                <LogIn className="w-3.5 h-3.5" aria-hidden="true" /> লগইন করুন
              </Link>
            </div>
          </div>
        </div>
      </header>

      {/* ═══════════ NAVIGATION ═══════════ */}
      <nav
        aria-label="মূল নেভিগেশন"
        className="bg-[#0a4d8c] text-white sticky top-0 z-50 shadow-lg border-t border-blue-700/50"
      >
        <div className="max-w-7xl mx-auto px-4">
          <div className="flex items-center gap-1 overflow-x-auto whitespace-nowrap scrollbar-none text-sm font-medium">
            <Link href="#" aria-current="page" className={`flex items-center gap-1.5 px-3 py-2 bg-[#083b6b] text-white hover:bg-[#062f56] transition rounded-sm ${focusRingWhite}`}>
              <Home className="w-4 h-4" aria-hidden="true" /> হোম
            </Link>
            <a href="#about" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <Users className="w-4 h-4" aria-hidden="true" /> আমাদের সম্পর্কে
            </a>
            <a href="#academic" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <BookOpen className="w-4 h-4" aria-hidden="true" /> একাডেমিক
            </a>
            <a href="#downloads" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <Download className="w-4 h-4" aria-hidden="true" /> ডাউনলোড
            </a>
            <a href="#gallery" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <ImageIcon className="w-4 h-4" aria-hidden="true" /> গ্যালারি
            </a>
            <a href="#notices" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <Megaphone className="w-4 h-4" aria-hidden="true" /> নোটিশ
            </a>
            <a href="#teachers" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <User className="w-4 h-4" aria-hidden="true" /> শিক্ষকবৃন্দ
            </a>
            <a href="#classes" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <GraduationCap className="w-4 h-4" aria-hidden="true" /> ছাত্র-ছাত্রী
            </a>
            <a href="#contact" className={`flex items-center gap-1.5 px-3 py-2 hover:bg-[#083b6b] transition rounded-sm ${focusRingWhite}`}>
              <Phone className="w-4 h-4" aria-hidden="true" /> যোগাযোগ
            </a>
          </div>
        </div>
      </nav>

      {/* ═══════════ HERO ═══════════ */}
      <section id="about" className="py-4 bg-white dark:bg-slate-900 scroll-mt-14">
        <div className="max-w-7xl mx-auto px-4">
          <div className="grid grid-cols-1 lg:grid-cols-12 gap-3 items-stretch">

            {/* Goals/Targets — mobile-এ ২য়, lg-তে বামে */}
            <div className="lg:col-span-3 order-2 lg:order-1 bg-white dark:bg-slate-800/50 rounded-xl p-4 border border-slate-200 dark:border-slate-700 shadow-sm">
              <h2 className="flex items-center gap-1.5 text-base font-bold text-[#0a4d8c] dark:text-blue-400 mb-2 pb-2 border-b border-slate-200 dark:border-slate-700">
                <Target className="w-4 h-4" aria-hidden="true" /> আমাদের উদ্দেশ্য ও লক্ষ্য
              </h2>
              {goals.length === 0 && targets.length === 0 ? (
                <p className="text-xs text-slate-400 text-center py-3">তথ্য যুক্ত করা হয়নি</p>
              ) : (
                <div className="space-y-3">
                  {goals.length > 0 && (
                    <div>
                      <h3 className="flex items-center gap-1.5 text-sm font-bold text-emerald-600 dark:text-emerald-400 mb-1.5">
                        <span className="w-1.5 h-1.5 rounded-full bg-emerald-500" aria-hidden="true"></span> উদ্দেশ্য
                      </h3>
                      <ul className="space-y-1.5 text-xs text-slate-600 dark:text-slate-300">
                        {goals.map((g, i) => (
                          <li key={i} className="flex items-start gap-1.5">
                            <CheckCircle2 className="w-3.5 h-3.5 text-emerald-500 shrink-0 mt-0.5" aria-hidden="true" />
                            <span>{g}</span>
                          </li>
                        ))}
                      </ul>
                    </div>
                  )}
                  {targets.length > 0 && (
                    <div>
                      <h3 className="flex items-center gap-1.5 text-sm font-bold text-amber-600 dark:text-amber-400 mb-1.5">
                        <span className="w-1.5 h-1.5 rounded-full bg-amber-500" aria-hidden="true"></span> লক্ষ্য
                      </h3>
                      <ul className="space-y-1.5 text-xs text-slate-600 dark:text-slate-300">
                        {targets.map((t, i) => (
                          <li key={i} className="flex items-start gap-1.5">
                            <CheckCircle2 className="w-3.5 h-3.5 text-amber-500 shrink-0 mt-0.5" aria-hidden="true" />
                            <span>{t}</span>
                          </li>
                        ))}
                      </ul>
                    </div>
                  )}
                </div>
              )}
            </div>

            {/* Images + Features — mobile-এ ১ম, lg-তে মাঝে */}
            <div className="lg:col-span-6 order-1 lg:order-2 flex flex-col gap-3">
              <div className="relative w-full h-56 md:h-72 lg:h-[300px]">
                <div className="grid grid-cols-2 grid-rows-2 gap-2 w-full h-full">
                  {heroImages.slice(0, 4).map((img, idx) => (
                    <div
                      key={idx}
                      className="relative w-full h-full rounded-xl overflow-hidden shadow-lg border-2 border-slate-200 dark:border-slate-700"
                    >
                      <SafeImage
                        src={img}
                        alt={`${schoolName} - ছবি ${idx + 1}`}
                        fill
                        sizes="(max-width: 1024px) 50vw, 25vw"
                        priority={idx === 0}
                        className="object-cover"
                      />
                    </div>
                  ))}
                </div>
                {heroCaption && (
                  <div className="absolute bottom-2 right-2 bg-black/70 backdrop-blur-sm px-3 py-1.5 rounded-md z-10">
                    <p className="text-white text-right text-xs font-bold italic">{heroCaption}</p>
                  </div>
                )}
              </div>

              {/* Features */}
              {features.length === 0 ? (
                <p className="text-xs text-slate-400 text-center py-4">বৈশিষ্ট্য যুক্ত করা হয়নি</p>
              ) : (
                <div className="grid grid-cols-3 gap-2.5 flex-1">
                  {features.slice(0, 6).map((item, idx) => {
                    const Icon = item.icon;
                    return (
                      <div
                        key={idx}
                        className="flex flex-col items-center justify-center text-center group bg-slate-50 dark:bg-slate-800/60 rounded-xl p-2.5 border border-slate-200 dark:border-slate-700 shadow-sm hover:shadow-md transition"
                      >
                        <div className={`w-9 h-9 rounded-full ${item.color} text-white flex items-center justify-center shadow-sm mb-1.5 transition transform group-hover:scale-110 shrink-0`}>
                          <Icon className="w-4 h-4" aria-hidden="true" />
                        </div>
                        <h3 className="font-bold text-xs text-slate-800 dark:text-slate-100 leading-tight mb-0.5">
                          {item.title}
                        </h3>
                        <p className="text-[11px] text-slate-500 dark:text-slate-400 leading-tight line-clamp-2">
                          {item.desc}
                        </p>
                      </div>
                    );
                  })}
                </div>
              )}
            </div>

            {/* Director + Head — mobile/lg-তে ডানে */}
            <div className="lg:col-span-3 order-3 flex flex-col gap-3">
              {director.name && (
                <div className="bg-white dark:bg-slate-800/50 rounded-xl p-3 border border-slate-200 dark:border-slate-700 shadow-sm text-center flex-1 flex flex-col items-center justify-center">
                  <div className="relative w-24 h-24 md:w-28 md:h-28 rounded-full overflow-hidden border-4 border-blue-200 dark:border-slate-700 shadow-md mx-auto mb-2 bg-slate-200 dark:bg-slate-800 shrink-0">
                    <SafeImage src={director.photo} alt={`${director.name} - ${director.title}`} fill sizes="112px" className="object-cover" />
                  </div>
                  <div className="text-xs font-bold text-blue-600 dark:text-blue-400 mb-0.5">পরিচালকের পরিচিতি</div>
                  <h4 className="text-base font-bold text-slate-800 dark:text-slate-100 leading-tight">{director.name}</h4>
                  <span className="text-xs font-medium text-emerald-600 dark:text-emerald-400">{director.title}</span>
                  {director.quote && (
                    <p className="text-xs text-slate-500 dark:text-slate-400 mt-1.5 leading-snug italic line-clamp-3">
                      &ldquo;{director.quote}&rdquo;
                    </p>
                  )}
                </div>
              )}
              {headTeacher.name && (
                <div className="bg-white dark:bg-slate-800/50 rounded-xl p-3 border border-slate-200 dark:border-slate-700 shadow-sm text-center flex-1 flex flex-col items-center justify-center">
                  <div className="relative w-24 h-24 md:w-28 md:h-28 rounded-full overflow-hidden border-4 border-emerald-200 dark:border-slate-700 shadow-md mx-auto mb-2 bg-slate-200 dark:bg-slate-800 shrink-0">
                    <SafeImage src={headTeacher.photo} alt={`${headTeacher.name} - ${headTeacher.title}`} fill sizes="112px" className="object-cover" />
                  </div>
                  <div className="text-xs font-bold text-emerald-600 dark:text-emerald-400 mb-0.5">প্রধান শিক্ষকের পরিচিতি</div>
                  <h4 className="text-base font-bold text-slate-800 dark:text-slate-100 leading-tight">{headTeacher.name}</h4>
                  <span className="text-xs font-medium text-blue-600 dark:text-blue-400">{headTeacher.title}</span>
                  {headTeacher.quote && (
                    <p className="text-xs text-slate-500 dark:text-slate-400 mt-1.5 leading-snug italic line-clamp-3">
                      &ldquo;{headTeacher.quote}&rdquo;
                    </p>
                  )}
                </div>
              )}
            </div>
          </div>
        </div>
      </section>

      {/* ═══════════ CLASSES + MEDIUM + RESULTS ═══════════ */}
      <section id="academic" className="py-4 bg-slate-50 dark:bg-slate-950 border-t border-slate-200 dark:border-slate-800 scroll-mt-14">
        <div className="max-w-7xl mx-auto px-4">
          <div className="grid grid-cols-1 lg:grid-cols-12 gap-3">

            <div id="classes" className="lg:col-span-5 bg-white dark:bg-slate-900 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm scroll-mt-14">
              <h3 className="text-base font-bold text-[#0a4d8c] dark:text-blue-400 mb-2.5 flex items-center gap-1.5">
                <School className="w-4 h-4" aria-hidden="true" /> শ্রেণি সমূহ
              </h3>
              {classList.length === 0 ? (
                <p className="text-xs text-slate-400 text-center py-4">কোনো শ্রেণি যুক্ত করা হয়নি</p>
              ) : (
                <div className="grid grid-cols-3 gap-2">
                  {classList.slice(0, 9).map((cls, idx) => (
                    <div key={idx} className={`${cls.bg} rounded-lg p-2 text-center font-bold shadow-sm border`}>
                      <div className="text-sm font-bold leading-tight">{cls.name}</div>
                      {cls.age && <div className="text-[11px] opacity-80">({cls.age})</div>}
                    </div>
                  ))}
                </div>
              )}
            </div>

            <div className="lg:col-span-3 bg-white dark:bg-slate-900 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm text-center flex flex-col items-center justify-between">
              <div className="w-full">
                <h3 className="text-base font-bold text-[#0a4d8c] dark:text-blue-400 mb-2.5 flex items-center justify-center gap-1.5">
                  <Library className="w-4 h-4" aria-hidden="true" /> শিক্ষার মাধ্যম
                </h3>
                <div className="w-14 h-14 rounded-xl bg-emerald-500 text-white flex items-center justify-center mx-auto mb-2 shadow-md">
                  <BookOpen className="w-7 h-7" aria-hidden="true" />
                </div>
                <h4 className="text-sm font-bold text-slate-800 dark:text-slate-100">{mediumTitle}</h4>
                <p className="text-xs text-slate-500 dark:text-slate-400">{mediumSubtitle}</p>
              </div>
              {mediumQuote && (
                <p className="text-xs text-slate-600 dark:text-slate-300 italic bg-slate-50 dark:bg-slate-950 p-2.5 rounded-lg border border-slate-200 dark:border-slate-800 mt-2.5 w-full">
                  &ldquo;{mediumQuote}&rdquo;
                </p>
              )}
            </div>

            <div className="lg:col-span-4 bg-white dark:bg-slate-900 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm">
              <h3 className="text-base font-bold text-[#0a4d8c] dark:text-blue-400 mb-2.5 flex items-center gap-1.5">
                <Award className="w-4 h-4" aria-hidden="true" /> ফলাফল দেখুন
              </h3>
              {classList.length === 0 ? (
                <p className="text-xs text-slate-400 text-center py-4">শ্রেণি যুক্ত হলে ফলাফল দেখা যাবে</p>
              ) : (
                <>
                  <div className="grid grid-cols-3 gap-2 text-center">
                    {classList.slice(0, 9).map((cls, idx) => (
                      <Link
                        key={idx}
                        href="/login"
                        aria-label={`${cls.name} ফলাফল দেখতে লগইন করুন`}
                        className={`bg-slate-50 dark:bg-slate-950 border border-slate-200 dark:border-slate-800 rounded-md py-2 px-2 text-xs font-bold text-slate-700 dark:text-slate-300 hover:bg-blue-50 dark:hover:bg-blue-950/30 hover:text-[#0a4d8c] dark:hover:text-blue-400 transition ${focusRing}`}
                      >
                        {cls.name}
                      </Link>
                    ))}
                  </div>
                  <p className="text-[11px] text-slate-400 dark:text-slate-500 mt-2 text-center">ফলাফল দেখতে লগইন করুন</p>
                </>
              )}
            </div>
          </div>
        </div>
      </section>

      {/* ═══════════ DOWNLOADS + NOTICES + GALLERY ═══════════ */}
      <section id="downloads" className="py-4 bg-white dark:bg-slate-900 border-t border-slate-200 dark:border-slate-800 scroll-mt-14">
        <div className="max-w-7xl mx-auto px-4">
          <div className="grid grid-cols-1 lg:grid-cols-12 gap-3">

            <div className="lg:col-span-6 bg-slate-50 dark:bg-slate-950 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm">
              <div className="flex items-center gap-2 mb-3 pb-2 border-b border-slate-200 dark:border-slate-700">
                <Download className="w-5 h-5 text-emerald-600 dark:text-emerald-400" aria-hidden="true" />
                <div>
                  <h3 className="text-base font-bold text-slate-800 dark:text-slate-100 leading-tight">ডাউনলোড সেকশন</h3>
                  <p className="text-xs text-slate-500 dark:text-slate-400 leading-tight">প্রয়োজনীয় সকল শিক্ষাসামগ্রী এক জায়গায়</p>
                </div>
              </div>
              {downloadItems.length === 0 ? (
                <p className="text-xs text-slate-400 text-center py-4">কোনো ফাইল যুক্ত করা হয়নি</p>
              ) : (
                <div className="grid grid-cols-2 gap-2.5">
                  {downloadItems.map((dl, idx) => (
                    <div
                      key={idx}
                      className={`${dl.cardBg} ${dl.cardBorder} p-3 rounded-lg border text-center flex flex-col justify-between hover:shadow-md transition`}
                    >
                      <div>
                        <FileText className={`w-6 h-6 mx-auto mb-1.5 ${dl.iconColor}`} aria-hidden="true" />
                        <div className="text-sm font-bold text-slate-800 dark:text-slate-200 leading-tight">{dl.name}</div>
                        <div className="text-[11px] text-slate-500 dark:text-slate-400 mb-2">{dl.tag}</div>
                      </div>
                      {dl.url ? (
                        <a
                          href={dl.url}
                          target="_blank"
                          rel="noopener noreferrer"
                          aria-label={`${dl.name} ডাউনলোড করুন`}
                          className={`${dl.btnBg} text-white text-xs font-bold py-1.5 px-3 rounded shadow transition inline-block ${focusRing}`}
                        >
                          ডাউনলোড
                        </a>
                      ) : (
                        <span
                          aria-disabled="true"
                          className="bg-slate-300 dark:bg-slate-700 text-slate-500 dark:text-slate-400 text-xs font-bold py-1.5 px-3 rounded inline-block cursor-not-allowed"
                        >
                          শীঘ্রই আসছে
                        </span>
                      )}
                    </div>
                  ))}
                </div>
              )}
            </div>

            <div id="notices" className="lg:col-span-3 bg-slate-50 dark:bg-slate-950 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm scroll-mt-14">
              <h3 className="text-sm font-bold text-[#0a4d8c] dark:text-blue-400 flex items-center gap-1.5 mb-3 pb-2 border-b border-slate-200 dark:border-slate-700">
                <Megaphone className="w-4 h-4 text-rose-600" aria-hidden="true" /> সাম্প্রতিক নোটিশ
              </h3>
              <div className="space-y-2">
                {noticeList.length > 0 ? (
                  noticeList.slice(0, 4).map((n) => (
                    <div
                      key={n.id}
                      className="flex items-start gap-2 bg-white dark:bg-slate-900 p-2.5 rounded-lg border border-slate-200 dark:border-slate-800"
                    >
                      <Pin className="w-3.5 h-3.5 text-rose-500 shrink-0 mt-0.5" aria-hidden="true" />
                      <div className="flex-1 min-w-0">
                        <div className="font-bold text-xs text-slate-800 dark:text-slate-200 leading-snug line-clamp-2">
                          {n.title}
                        </div>
                        <div className="text-[11px] text-slate-400 dark:text-slate-500">
                          {n.createdAt ? new Date(n.createdAt).toLocaleDateString("bn-BD") : ""}
                        </div>
                      </div>
                    </div>
                  ))
                ) : (
                  <p className="text-xs text-slate-400 text-center py-3">কোনো নোটিশ নেই</p>
                )}
              </div>
            </div>

            <div id="gallery" className="lg:col-span-3 bg-slate-50 dark:bg-slate-950 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm scroll-mt-14">
              <h3 className="text-sm font-bold text-[#0a4d8c] dark:text-blue-400 flex items-center gap-1.5 mb-3 pb-2 border-b border-slate-200 dark:border-slate-700">
                <ImageIcon className="w-4 h-4 text-emerald-600" aria-hidden="true" /> গ্যালারি
              </h3>
              {galleryImages.length > 0 ? (
                <div className="grid grid-cols-2 gap-2">
                  {galleryImages.map((img, idx) => (
                    <div
                      key={idx}
                      className="relative aspect-square rounded-lg overflow-hidden border border-slate-200 dark:border-slate-800"
                    >
                      <SafeImage
                        src={img}
                        alt={`${schoolName} গ্যালারি ছবি ${idx + 1}`}
                        fill
                        sizes="(max-width: 1024px) 40vw, 150px"
                        className="object-cover hover:scale-110 transition duration-300"
                      />
                    </div>
                  ))}
                </div>
              ) : (
                <p className="text-xs text-slate-400 text-center py-3">কোনো ছবি নেই</p>
              )}
            </div>
          </div>
        </div>
      </section>

      {/* ═══════════ COMMITTEE + TEACHERS ═══════════ */}
      <section id="teachers" className="py-4 bg-slate-50 dark:bg-slate-950 border-t border-slate-200 dark:border-slate-800 scroll-mt-14">
        <div className="max-w-7xl mx-auto px-4">
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-3">

            {/* Committee */}
            <div className="bg-white dark:bg-slate-900 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm">
              <div className="bg-[#0a4d8c] text-white text-center py-2 rounded-lg mb-3 shadow-sm">
                <h3 className="text-base font-bold">পরিচালকবৃন্দ</h3>
              </div>
              {committeeList.length === 0 ? (
                <p className="text-xs text-slate-400 text-center py-4">কোনো তথ্য যুক্ত করা হয়নি</p>
              ) : (
                <div className="overflow-auto max-h-[420px]">
                  <table className="w-full text-left text-sm border-collapse">
                    <thead className="sticky top-0 z-10 bg-[#0a4d8c] text-white">
                      <tr>
                        <th scope="col" className="p-2 font-bold text-center w-12">ক্রম</th>
                        <th scope="col" className="p-2 font-bold w-14">ছবি</th>
                        <th scope="col" className="p-2 font-bold">নাম</th>
                        <th scope="col" className="p-2 font-bold">পদবী</th>
                        <th scope="col" className="p-2 font-bold text-right">মোবাইল</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-slate-100 dark:divide-slate-800">
                      {committeeList.map((c) => (
                        <tr key={c.sl} className="hover:bg-blue-50/50 dark:hover:bg-slate-800/50 transition">
                          <td className="p-2 text-center font-bold text-slate-500 dark:text-slate-400">{c.sl}</td>
                          <td className="p-2">
                            <div className="relative w-8 h-8 rounded-full overflow-hidden bg-slate-200 dark:bg-slate-700 border border-slate-300 dark:border-slate-600">
                              {c.photo ? (
                                <SafeImage src={c.photo} alt={c.name} fill sizes="32px" className="object-cover" />
                              ) : (
                                <div className="w-full h-full flex items-center justify-center text-xs font-bold text-slate-500 bg-gradient-to-br from-slate-200 to-slate-300 dark:from-slate-700 dark:to-slate-600">
                                  {c.name.charAt(0)}
                                </div>
                              )}
                            </div>
                          </td>
                          <td className="p-2 font-bold text-slate-800 dark:text-slate-200">{c.name}</td>
                          <td className="p-2 text-slate-600 dark:text-slate-400">{c.role}</td>
                          <td className="p-2 text-right font-mono font-semibold text-slate-700 dark:text-slate-300">{c.phone}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </div>

            {/* Teachers */}
            <div className="bg-white dark:bg-slate-900 rounded-xl p-4 border border-slate-200 dark:border-slate-800 shadow-sm">
              <div className="bg-[#0a4d8c] text-white text-center py-2 rounded-lg mb-3 shadow-sm">
                <h3 className="text-base font-bold">শিক্ষকমণ্ডলী</h3>
              </div>
              {staffList.length === 0 ? (
                <p className="text-xs text-slate-400 text-center py-4">কোনো শিক্ষক যুক্ত করা হয়নি</p>
              ) : (
                <div className="overflow-auto max-h-[420px]">
                  <table className="w-full text-left text-sm border-collapse">
                    <thead className="sticky top-0 z-10 bg-[#0a4d8c] text-white">
                      <tr>
                        <th scope="col" className="p-2 font-bold text-center w-12">ক্রম</th>
                        <th scope="col" className="p-2 font-bold w-14">ছবি</th>
                        <th scope="col" className="p-2 font-bold">নাম</th>
                        <th scope="col" className="p-2 font-bold">পদবী</th>
                        <th scope="col" className="p-2 font-bold text-right">মোবাইল</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-slate-100 dark:divide-slate-800">
                      {staffList.map((stf) => (
                        <tr key={stf.sl} className="hover:bg-blue-50/50 dark:hover:bg-slate-800/50 transition">
                          <td className="p-2 text-center font-bold text-slate-500 dark:text-slate-400">{stf.sl}</td>
                          <td className="p-2">
                            <div className="relative w-8 h-8 rounded-full overflow-hidden bg-slate-200 dark:bg-slate-700 border border-slate-300 dark:border-slate-600">
                              {stf.photo ? (
                                <SafeImage src={stf.photo} alt={stf.name} fill sizes="32px" className="object-cover" />
                              ) : (
                                <div className="w-full h-full flex items-center justify-center text-xs font-bold text-slate-500 bg-gradient-to-br from-slate-200 to-slate-300 dark:from-slate-700 dark:to-slate-600">
                                  {stf.name.charAt(0)}
                                </div>
                              )}
                            </div>
                          </td>
                          <td className="p-2 font-bold text-slate-800 dark:text-slate-200">{stf.name}</td>
                          <td className="p-2 text-slate-600 dark:text-slate-400">{stf.role}</td>
                          <td className="p-2 text-right font-mono font-semibold text-slate-700 dark:text-slate-300">{stf.phone}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </div>
          </div>
        </div>
      </section>

{/* ═══════════ CONTACT (এক লাইন) ═══════════ */}
<section id="contact" className="py-3 bg-white dark:bg-slate-900 border-t border-slate-200 dark:border-slate-800 scroll-mt-14">
  <div className="max-w-7xl mx-auto px-4">
    <div className="bg-gradient-to-r from-[#0a4d8c] to-[#0d5ca8] rounded-xl px-5 py-3 text-white shadow-xl">
      <div className="flex flex-wrap items-center justify-center gap-x-4 gap-y-1 text-sm">
        <div className="flex items-center gap-1.5">
          <MapPin className="w-4 h-4 text-emerald-300 shrink-0" aria-hidden="true" />
          <span>{schoolAddress}</span>
        </div>
        {schoolPhone && (
          <>
            <span className="hidden md:inline text-blue-300" aria-hidden="true">|</span>
            <div className="flex items-center gap-1.5">
              <Phone className="w-4 h-4 text-emerald-300 shrink-0" aria-hidden="true" />
              <span>{schoolPhone}</span>
            </div>
          </>
        )}
        {schoolEmail && (
          <>
            <span className="hidden md:inline text-blue-300" aria-hidden="true">|</span>
            <div className="flex items-center gap-1.5">
              <Mail className="w-4 h-4 text-emerald-300 shrink-0" aria-hidden="true" />
              <span>{schoolEmail}</span>
            </div>
          </>
        )}
      </div>
    </div>
  </div>
</section>

      {/* ═══════════ FOOTER ═══════════ */}
      <footer className="bg-[#083b6b] dark:bg-slate-950 text-white py-4 border-t border-blue-900 dark:border-slate-800">
        <div className="max-w-7xl mx-auto px-4">
          <div className="flex flex-col md:flex-row items-center justify-between gap-3">
            <div className="flex items-center gap-2.5">
              <div className="relative w-9 h-9 rounded-full border-2 border-white/30 bg-white/10 overflow-hidden">
                {schoolLogo ? (
                  <Image src={schoolLogo} alt={`${schoolName} লোগো`} fill sizes="36px" className="object-cover" />
                ) : (
                  <div className="w-full h-full flex items-center justify-center">
                    <GraduationCap className="w-4 h-4 text-white" aria-hidden="true" />
                  </div>
                )}
              </div>
              <div>
                <div className="font-bold text-sm">{schoolName}</div>
                <div className="text-[11px] text-blue-200">{schoolAddress}</div>
              </div>
            </div>
            <div className="text-center md:text-right text-blue-200 text-xs">
              © {new Date().getFullYear()} {schoolName}। {footerText}
            </div>
            <div className="text-blue-300 text-xs">
              Powered by <span className="font-bold text-white">KinderERP</span>
            </div>
          </div>
        </div>
      </footer>
    </div>
  );
}