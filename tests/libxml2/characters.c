#include "guest.h"

#include <libxml/chvalid.h>
#include <libxml/xmlunicode.h>

// What is written down of a function is how many characters it says yes to,
// where they begin and end, and a sum over them all. Every character of the
// first blocks is asked about, and of the rest enough to meet each block.
static void over_all(const char* what, int (*is)(int)) {
    int yes = 0, first = -1, last = -1;
    unsigned sum = 0;
    for (int c = 0; c < 0x110000; c += c < 0x600 ? 1 : c < 0x10000 ? 13 : c < 0x30000 ? 61 : 4093)
        if (is(c)) {
            if (!yes++) first = c;
            last = c;
            sum = sum * 31 + (unsigned)c;
        }
    say("%s: %d from %x to %x, %08x", what, yes, first, last, sum);
}

static const struct {
    const char* name;
    int (*is)(int);
} kUnicode[] = {
#define U(name) {#name, xmlUCSIs##name}
    U(AegeanNumbers), U(AlphabeticPresentationForms), U(Arabic), U(ArabicPresentationFormsA),
    U(ArabicPresentationFormsB), U(Armenian), U(Arrows), U(BasicLatin), U(Bengali), U(BlockElements),
    U(Bopomofo), U(BopomofoExtended), U(BoxDrawing), U(BraillePatterns), U(Buhid), U(ByzantineMusicalSymbols),
    U(CJKCompatibility), U(CJKCompatibilityForms), U(CJKCompatibilityIdeographs),
    U(CJKCompatibilityIdeographsSupplement), U(CJKRadicalsSupplement), U(CJKSymbolsandPunctuation),
    U(CJKUnifiedIdeographs), U(CJKUnifiedIdeographsExtensionA), U(CJKUnifiedIdeographsExtensionB), U(CatC),
    U(CatCc), U(CatCf), U(CatCo), U(CatCs), U(CatL), U(CatLl), U(CatLm), U(CatLo), U(CatLt), U(CatLu),
    U(CatM), U(CatMc), U(CatMe), U(CatMn), U(CatN), U(CatNd), U(CatNl), U(CatNo), U(CatP), U(CatPc),
    U(CatPd), U(CatPe), U(CatPf), U(CatPi), U(CatPo), U(CatPs), U(CatS), U(CatSc), U(CatSk), U(CatSm),
    U(CatSo), U(CatZ), U(CatZl), U(CatZp), U(CatZs), U(Cherokee), U(CombiningDiacriticalMarks),
    U(CombiningDiacriticalMarksforSymbols), U(CombiningHalfMarks), U(CombiningMarksforSymbols),
    U(ControlPictures), U(CurrencySymbols), U(CypriotSyllabary), U(Cyrillic), U(CyrillicSupplement), U(Deseret),
    U(Devanagari), U(Dingbats), U(EnclosedAlphanumerics), U(EnclosedCJKLettersandMonths), U(Ethiopic),
    U(GeneralPunctuation), U(GeometricShapes), U(Georgian), U(Gothic), U(Greek), U(GreekExtended),
    U(GreekandCoptic), U(Gujarati), U(Gurmukhi), U(HalfwidthandFullwidthForms), U(HangulCompatibilityJamo),
    U(HangulJamo), U(HangulSyllables), U(Hanunoo), U(Hebrew), U(HighPrivateUseSurrogates), U(HighSurrogates),
    U(Hiragana), U(IPAExtensions), U(IdeographicDescriptionCharacters), U(Kanbun), U(KangxiRadicals),
    U(Kannada), U(Katakana), U(KatakanaPhoneticExtensions), U(Khmer), U(KhmerSymbols), U(Lao),
    U(Latin1Supplement), U(LatinExtendedA), U(LatinExtendedAdditional), U(LatinExtendedB), U(LetterlikeSymbols),
    U(Limbu), U(LinearBIdeograms), U(LinearBSyllabary), U(LowSurrogates), U(Malayalam),
    U(MathematicalAlphanumericSymbols), U(MathematicalOperators), U(MiscellaneousMathematicalSymbolsA),
    U(MiscellaneousMathematicalSymbolsB), U(MiscellaneousSymbols), U(MiscellaneousSymbolsandArrows),
    U(MiscellaneousTechnical), U(Mongolian), U(MusicalSymbols), U(Myanmar), U(NumberForms), U(Ogham),
    U(OldItalic), U(OpticalCharacterRecognition), U(Oriya), U(Osmanya), U(PhoneticExtensions), U(PrivateUse),
    U(PrivateUseArea), U(Runic), U(Shavian), U(Sinhala), U(SmallFormVariants), U(SpacingModifierLetters),
    U(Specials), U(SuperscriptsandSubscripts), U(SupplementalArrowsA), U(SupplementalArrowsB),
    U(SupplementalMathematicalOperators), U(SupplementaryPrivateUseAreaA), U(SupplementaryPrivateUseAreaB),
    U(Syriac), U(Tagalog), U(Tagbanwa), U(Tags), U(TaiLe), U(TaiXuanJingSymbols), U(Tamil), U(Telugu),
    U(Thaana), U(Thai), U(Tibetan), U(Ugaritic), U(UnifiedCanadianAboriginalSyllabics), U(VariationSelectors),
    U(VariationSelectorsSupplement), U(YiRadicals), U(YiSyllables), U(YijingHexagramSymbols),
#undef U
};

// XML's own classes: the functions, and the headers' macros, which read the
// library's ranges as variables.
#define CLASSES(C) C(BaseChar) C(Blank) C(Char) C(Combining) C(Digit) C(Extender) C(Ideographic) C(PubidChar)
#define BOTH(name)                                                   \
    static int is_##name(int c) { return xmlIs##name((unsigned)c); } \
    static int by_##name(int c) { return xmlIs##name##Q((unsigned)c) != 0; }
CLASSES(BOTH)

static void group(const char* what, const xmlChRangeGroup* g) {
    unsigned sum = 0;
    for (int i = 0; i < g->nbShortRange; ++i) sum = sum * 31 + g->shortRange[i].low * 7 + g->shortRange[i].high;
    for (int i = 0; i < g->nbLongRange; ++i) sum = sum * 31 + g->longRange[i].low * 7 + g->longRange[i].high;
    say("%s: %d short, %d long, %08x, %s", what, g->nbShortRange, g->nbLongRange, sum,
        g->shortRange && !g->nbShortRange ? "with an address for none" : "as it says");
}

void classes(void) {
#define ASK(name)                       \
    over_all("xmlIs" #name, is_##name); \
    over_all("xmlIs" #name "Q", by_##name);
    CLASSES(ASK)
    over_all("xmlIsLetter", xmlIsLetter);
    group("BaseChar", &xmlIsBaseCharGroup);
    group("Char", &xmlIsCharGroup);
    group("Combining", &xmlIsCombiningGroup);
    group("Digit", &xmlIsDigitGroup);
    group("Extender", &xmlIsExtenderGroup);
    group("Ideographic", &xmlIsIdeographicGroup);

    // Ranges of the program's own.
    static const xmlChSRange narrow[] = {{0x20, 0x2f}, {0x100, 0x100}, {0x3000, 0x30ff}};
    static const xmlChLRange wide[] = {{0x10000, 0x10010}, {0x20000, 0x2ffff}};
    const xmlChRangeGroup both = {3, 2, narrow, wide}, one = {1, 0, narrow, 0}, none = {0, 0, 0, 0};
    say("CharInRange %d%d%d%d%d%d%d", xmlCharInRange(0x20, &both), xmlCharInRange(0x30, &both),
        xmlCharInRange(0x100, &both), xmlCharInRange(0x30ff, &both), xmlCharInRange(0x10010, &both),
        xmlCharInRange(0x10011, &both), xmlCharInRange(0x2ffff, &both));
    say("...of fewer %d%d%d%d, of no group %d", xmlCharInRange(0x2f, &one), xmlCharInRange(0x10000, &one),
        xmlCharInRange(0x2f, &none), xmlCharInRange(0x10000, &none), xmlCharInRange(0x20, 0));

    for (unsigned i = 0; i < sizeof kUnicode / sizeof kUnicode[0]; ++i) over_all(kUnicode[i].name, kUnicode[i].is);
    say("by name: %d%d%d, %d%d%d", xmlUCSIsBlock(0x3042, "Hiragana"), xmlUCSIsBlock(0x30a2, "Hiragana"),
        xmlUCSIsBlock(0x3042, "NoSuch"), xmlUCSIsCat('A', "Lu"), xmlUCSIsCat('a', "Lu"), xmlUCSIsCat('a', "Qq"));
}
