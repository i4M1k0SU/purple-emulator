// Part of core/src/bridge/xml_bridge.mm: which class a character is of -- XML's own, and Unicode's blocks and categories.

namespace ios32 {

namespace {

// (character, a program's own table of ranges). The struct is two counts and
// two addresses; the ranges themselves are laid out the same on both sides.
void inRange(Call& c) {
    const unsigned value = c.word();
    const uint32_t at = c.word();
    if (!c.holds(at, 16)) return c.ret(0);
    xmlChRangeGroup group{};
    group.nbShortRange = c.m().read<int32_t>(at);
    group.nbLongRange = c.m().read<int32_t>(at + 4);
    group.shortRange = reinterpret_cast<const xmlChSRange*>(
        c.bytes(c.m().read<uint32_t>(at + 8), int64_t{group.nbShortRange} * int64_t{sizeof(xmlChSRange)}));
    group.longRange = reinterpret_cast<const xmlChLRange*>(
        c.bytes(c.m().read<uint32_t>(at + 12), int64_t{group.nbLongRange} * int64_t{sizeof(xmlChLRange)}));
    if (!group.shortRange) group.nbShortRange = 0;
    if (!group.longRange) group.nbLongRange = 0;
    c.ret(xmlCharInRange(value, &group));
}

// ---- the ranges themselves, which the classes' macros read as variables

struct CharacterTable {
    std::string_view symbol;
    const xmlChRangeGroup* group;  // null for the one that is a byte to each character
};
const CharacterTable kCharacterTables[] = {
    {"_xmlIsBaseCharGroup", &xmlIsBaseCharGroup},
    {"_xmlIsCharGroup", &xmlIsCharGroup},
    {"_xmlIsCombiningGroup", &xmlIsCombiningGroup},
    {"_xmlIsDigitGroup", &xmlIsDigitGroup},
    {"_xmlIsExtenderGroup", &xmlIsExtenderGroup},
    {"_xmlIsIdeographicGroup", &xmlIsIdeographicGroup},
    {"_xmlIsPubidChar_tab", nullptr},
};
const CharacterTable* characterTableNamed(std::string_view symbol) {
    for (const CharacterTable& t : kCharacterTables)
        if (t.symbol == symbol) return &t;
    return nullptr;
}

uint32_t showCharacterTable(XmlState& b, const CharacterTable& t) {
    uint32_t& at = b.character_tables[&t];
    if (at) return at;
    if (!t.group) return at = b.guestText(xmlIsPubidChar_tab, sizeof xmlIsPubidChar_tab);
    const uint32_t small = static_cast<uint32_t>(t.group->nbShortRange) * sizeof(xmlChSRange);
    const uint32_t large = static_cast<uint32_t>(t.group->nbLongRange) * sizeof(xmlChLRange);
    const uint32_t block = b.heap.alloc(16 + large + small);
    if (!block) return 0;
    GuestMemory& m = b.memory();
    m.write<int32_t>(block, t.group->nbShortRange);
    m.write<int32_t>(block + 4, t.group->nbLongRange);
    m.write<uint32_t>(block + 8, small ? block + 16 + large : 0);
    m.write<uint32_t>(block + 12, large ? block + 16 : 0);
    if (large) memcpy(m.host(block + 16), t.group->longRange, large);
    if (small) memcpy(m.host(block + 16 + large), t.group->shortRange, small);
    return at = block;
}

const Entry kCharacterEntries[] = {
    // ---- XML's classes
    {"_xmlIsBaseChar", is<xmlIsBaseChar>, true},
    {"_xmlIsBlank", is<xmlIsBlank>, true},
    {"_xmlIsChar", is<xmlIsChar>, true},
    {"_xmlIsCombining", is<xmlIsCombining>, true},
    {"_xmlIsDigit", is<xmlIsDigit>, true},
    {"_xmlIsExtender", is<xmlIsExtender>, true},
    {"_xmlIsIdeographic", is<xmlIsIdeographic>, true},
    {"_xmlIsPubidChar", is<xmlIsPubidChar>, true},
    {"_xmlIsLetter", is<xmlIsLetter>, true},
    {"_xmlCharInRange", inRange, true},

    // ---- Unicode's blocks and categories, by name
    {"_xmlUCSIsBlock", is<xmlUCSIsBlock>, true},
    {"_xmlUCSIsCat", is<xmlUCSIsCat>, true},

    // ---- its categories
    {"_xmlUCSIsCatC", is<xmlUCSIsCatC>, true},
    {"_xmlUCSIsCatCc", is<xmlUCSIsCatCc>, true},
    {"_xmlUCSIsCatCf", is<xmlUCSIsCatCf>, true},
    {"_xmlUCSIsCatCo", is<xmlUCSIsCatCo>, true},
    {"_xmlUCSIsCatCs", is<xmlUCSIsCatCs>, true},
    {"_xmlUCSIsCatL", is<xmlUCSIsCatL>, true},
    {"_xmlUCSIsCatLl", is<xmlUCSIsCatLl>, true},
    {"_xmlUCSIsCatLm", is<xmlUCSIsCatLm>, true},
    {"_xmlUCSIsCatLo", is<xmlUCSIsCatLo>, true},
    {"_xmlUCSIsCatLt", is<xmlUCSIsCatLt>, true},
    {"_xmlUCSIsCatLu", is<xmlUCSIsCatLu>, true},
    {"_xmlUCSIsCatM", is<xmlUCSIsCatM>, true},
    {"_xmlUCSIsCatMc", is<xmlUCSIsCatMc>, true},
    {"_xmlUCSIsCatMe", is<xmlUCSIsCatMe>, true},
    {"_xmlUCSIsCatMn", is<xmlUCSIsCatMn>, true},
    {"_xmlUCSIsCatN", is<xmlUCSIsCatN>, true},
    {"_xmlUCSIsCatNd", is<xmlUCSIsCatNd>, true},
    {"_xmlUCSIsCatNl", is<xmlUCSIsCatNl>, true},
    {"_xmlUCSIsCatNo", is<xmlUCSIsCatNo>, true},
    {"_xmlUCSIsCatP", is<xmlUCSIsCatP>, true},
    {"_xmlUCSIsCatPc", is<xmlUCSIsCatPc>, true},
    {"_xmlUCSIsCatPd", is<xmlUCSIsCatPd>, true},
    {"_xmlUCSIsCatPe", is<xmlUCSIsCatPe>, true},
    {"_xmlUCSIsCatPf", is<xmlUCSIsCatPf>, true},
    {"_xmlUCSIsCatPi", is<xmlUCSIsCatPi>, true},
    {"_xmlUCSIsCatPo", is<xmlUCSIsCatPo>, true},
    {"_xmlUCSIsCatPs", is<xmlUCSIsCatPs>, true},
    {"_xmlUCSIsCatS", is<xmlUCSIsCatS>, true},
    {"_xmlUCSIsCatSc", is<xmlUCSIsCatSc>, true},
    {"_xmlUCSIsCatSk", is<xmlUCSIsCatSk>, true},
    {"_xmlUCSIsCatSm", is<xmlUCSIsCatSm>, true},
    {"_xmlUCSIsCatSo", is<xmlUCSIsCatSo>, true},
    {"_xmlUCSIsCatZ", is<xmlUCSIsCatZ>, true},
    {"_xmlUCSIsCatZl", is<xmlUCSIsCatZl>, true},
    {"_xmlUCSIsCatZp", is<xmlUCSIsCatZp>, true},
    {"_xmlUCSIsCatZs", is<xmlUCSIsCatZs>, true},

    // ---- its blocks
    {"_xmlUCSIsAegeanNumbers", is<xmlUCSIsAegeanNumbers>, true},
    {"_xmlUCSIsAlphabeticPresentationForms", is<xmlUCSIsAlphabeticPresentationForms>, true},
    {"_xmlUCSIsArabic", is<xmlUCSIsArabic>, true},
    {"_xmlUCSIsArabicPresentationFormsA", is<xmlUCSIsArabicPresentationFormsA>, true},
    {"_xmlUCSIsArabicPresentationFormsB", is<xmlUCSIsArabicPresentationFormsB>, true},
    {"_xmlUCSIsArmenian", is<xmlUCSIsArmenian>, true},
    {"_xmlUCSIsArrows", is<xmlUCSIsArrows>, true},
    {"_xmlUCSIsBasicLatin", is<xmlUCSIsBasicLatin>, true},
    {"_xmlUCSIsBengali", is<xmlUCSIsBengali>, true},
    {"_xmlUCSIsBlockElements", is<xmlUCSIsBlockElements>, true},
    {"_xmlUCSIsBopomofo", is<xmlUCSIsBopomofo>, true},
    {"_xmlUCSIsBopomofoExtended", is<xmlUCSIsBopomofoExtended>, true},
    {"_xmlUCSIsBoxDrawing", is<xmlUCSIsBoxDrawing>, true},
    {"_xmlUCSIsBraillePatterns", is<xmlUCSIsBraillePatterns>, true},
    {"_xmlUCSIsBuhid", is<xmlUCSIsBuhid>, true},
    {"_xmlUCSIsByzantineMusicalSymbols", is<xmlUCSIsByzantineMusicalSymbols>, true},
    {"_xmlUCSIsCJKCompatibility", is<xmlUCSIsCJKCompatibility>, true},
    {"_xmlUCSIsCJKCompatibilityForms", is<xmlUCSIsCJKCompatibilityForms>, true},
    {"_xmlUCSIsCJKCompatibilityIdeographs", is<xmlUCSIsCJKCompatibilityIdeographs>, true},
    {"_xmlUCSIsCJKCompatibilityIdeographsSupplement", is<xmlUCSIsCJKCompatibilityIdeographsSupplement>, true},
    {"_xmlUCSIsCJKRadicalsSupplement", is<xmlUCSIsCJKRadicalsSupplement>, true},
    {"_xmlUCSIsCJKSymbolsandPunctuation", is<xmlUCSIsCJKSymbolsandPunctuation>, true},
    {"_xmlUCSIsCJKUnifiedIdeographs", is<xmlUCSIsCJKUnifiedIdeographs>, true},
    {"_xmlUCSIsCJKUnifiedIdeographsExtensionA", is<xmlUCSIsCJKUnifiedIdeographsExtensionA>, true},
    {"_xmlUCSIsCJKUnifiedIdeographsExtensionB", is<xmlUCSIsCJKUnifiedIdeographsExtensionB>, true},
    {"_xmlUCSIsCherokee", is<xmlUCSIsCherokee>, true},
    {"_xmlUCSIsCombiningDiacriticalMarks", is<xmlUCSIsCombiningDiacriticalMarks>, true},
    {"_xmlUCSIsCombiningDiacriticalMarksforSymbols", is<xmlUCSIsCombiningDiacriticalMarksforSymbols>, true},
    {"_xmlUCSIsCombiningHalfMarks", is<xmlUCSIsCombiningHalfMarks>, true},
    {"_xmlUCSIsCombiningMarksforSymbols", is<xmlUCSIsCombiningMarksforSymbols>, true},
    {"_xmlUCSIsControlPictures", is<xmlUCSIsControlPictures>, true},
    {"_xmlUCSIsCurrencySymbols", is<xmlUCSIsCurrencySymbols>, true},
    {"_xmlUCSIsCypriotSyllabary", is<xmlUCSIsCypriotSyllabary>, true},
    {"_xmlUCSIsCyrillic", is<xmlUCSIsCyrillic>, true},
    {"_xmlUCSIsCyrillicSupplement", is<xmlUCSIsCyrillicSupplement>, true},
    {"_xmlUCSIsDeseret", is<xmlUCSIsDeseret>, true},
    {"_xmlUCSIsDevanagari", is<xmlUCSIsDevanagari>, true},
    {"_xmlUCSIsDingbats", is<xmlUCSIsDingbats>, true},
    {"_xmlUCSIsEnclosedAlphanumerics", is<xmlUCSIsEnclosedAlphanumerics>, true},
    {"_xmlUCSIsEnclosedCJKLettersandMonths", is<xmlUCSIsEnclosedCJKLettersandMonths>, true},
    {"_xmlUCSIsEthiopic", is<xmlUCSIsEthiopic>, true},
    {"_xmlUCSIsGeneralPunctuation", is<xmlUCSIsGeneralPunctuation>, true},
    {"_xmlUCSIsGeometricShapes", is<xmlUCSIsGeometricShapes>, true},
    {"_xmlUCSIsGeorgian", is<xmlUCSIsGeorgian>, true},
    {"_xmlUCSIsGothic", is<xmlUCSIsGothic>, true},
    {"_xmlUCSIsGreek", is<xmlUCSIsGreek>, true},
    {"_xmlUCSIsGreekExtended", is<xmlUCSIsGreekExtended>, true},
    {"_xmlUCSIsGreekandCoptic", is<xmlUCSIsGreekandCoptic>, true},
    {"_xmlUCSIsGujarati", is<xmlUCSIsGujarati>, true},
    {"_xmlUCSIsGurmukhi", is<xmlUCSIsGurmukhi>, true},
    {"_xmlUCSIsHalfwidthandFullwidthForms", is<xmlUCSIsHalfwidthandFullwidthForms>, true},
    {"_xmlUCSIsHangulCompatibilityJamo", is<xmlUCSIsHangulCompatibilityJamo>, true},
    {"_xmlUCSIsHangulJamo", is<xmlUCSIsHangulJamo>, true},
    {"_xmlUCSIsHangulSyllables", is<xmlUCSIsHangulSyllables>, true},
    {"_xmlUCSIsHanunoo", is<xmlUCSIsHanunoo>, true},
    {"_xmlUCSIsHebrew", is<xmlUCSIsHebrew>, true},
    {"_xmlUCSIsHighPrivateUseSurrogates", is<xmlUCSIsHighPrivateUseSurrogates>, true},
    {"_xmlUCSIsHighSurrogates", is<xmlUCSIsHighSurrogates>, true},
    {"_xmlUCSIsHiragana", is<xmlUCSIsHiragana>, true},
    {"_xmlUCSIsIPAExtensions", is<xmlUCSIsIPAExtensions>, true},
    {"_xmlUCSIsIdeographicDescriptionCharacters", is<xmlUCSIsIdeographicDescriptionCharacters>, true},
    {"_xmlUCSIsKanbun", is<xmlUCSIsKanbun>, true},
    {"_xmlUCSIsKangxiRadicals", is<xmlUCSIsKangxiRadicals>, true},
    {"_xmlUCSIsKannada", is<xmlUCSIsKannada>, true},
    {"_xmlUCSIsKatakana", is<xmlUCSIsKatakana>, true},
    {"_xmlUCSIsKatakanaPhoneticExtensions", is<xmlUCSIsKatakanaPhoneticExtensions>, true},
    {"_xmlUCSIsKhmer", is<xmlUCSIsKhmer>, true},
    {"_xmlUCSIsKhmerSymbols", is<xmlUCSIsKhmerSymbols>, true},
    {"_xmlUCSIsLao", is<xmlUCSIsLao>, true},
    {"_xmlUCSIsLatin1Supplement", is<xmlUCSIsLatin1Supplement>, true},
    {"_xmlUCSIsLatinExtendedA", is<xmlUCSIsLatinExtendedA>, true},
    {"_xmlUCSIsLatinExtendedAdditional", is<xmlUCSIsLatinExtendedAdditional>, true},
    {"_xmlUCSIsLatinExtendedB", is<xmlUCSIsLatinExtendedB>, true},
    {"_xmlUCSIsLetterlikeSymbols", is<xmlUCSIsLetterlikeSymbols>, true},
    {"_xmlUCSIsLimbu", is<xmlUCSIsLimbu>, true},
    {"_xmlUCSIsLinearBIdeograms", is<xmlUCSIsLinearBIdeograms>, true},
    {"_xmlUCSIsLinearBSyllabary", is<xmlUCSIsLinearBSyllabary>, true},
    {"_xmlUCSIsLowSurrogates", is<xmlUCSIsLowSurrogates>, true},
    {"_xmlUCSIsMalayalam", is<xmlUCSIsMalayalam>, true},
    {"_xmlUCSIsMathematicalAlphanumericSymbols", is<xmlUCSIsMathematicalAlphanumericSymbols>, true},
    {"_xmlUCSIsMathematicalOperators", is<xmlUCSIsMathematicalOperators>, true},
    {"_xmlUCSIsMiscellaneousMathematicalSymbolsA", is<xmlUCSIsMiscellaneousMathematicalSymbolsA>, true},
    {"_xmlUCSIsMiscellaneousMathematicalSymbolsB", is<xmlUCSIsMiscellaneousMathematicalSymbolsB>, true},
    {"_xmlUCSIsMiscellaneousSymbols", is<xmlUCSIsMiscellaneousSymbols>, true},
    {"_xmlUCSIsMiscellaneousSymbolsandArrows", is<xmlUCSIsMiscellaneousSymbolsandArrows>, true},
    {"_xmlUCSIsMiscellaneousTechnical", is<xmlUCSIsMiscellaneousTechnical>, true},
    {"_xmlUCSIsMongolian", is<xmlUCSIsMongolian>, true},
    {"_xmlUCSIsMusicalSymbols", is<xmlUCSIsMusicalSymbols>, true},
    {"_xmlUCSIsMyanmar", is<xmlUCSIsMyanmar>, true},
    {"_xmlUCSIsNumberForms", is<xmlUCSIsNumberForms>, true},
    {"_xmlUCSIsOgham", is<xmlUCSIsOgham>, true},
    {"_xmlUCSIsOldItalic", is<xmlUCSIsOldItalic>, true},
    {"_xmlUCSIsOpticalCharacterRecognition", is<xmlUCSIsOpticalCharacterRecognition>, true},
    {"_xmlUCSIsOriya", is<xmlUCSIsOriya>, true},
    {"_xmlUCSIsOsmanya", is<xmlUCSIsOsmanya>, true},
    {"_xmlUCSIsPhoneticExtensions", is<xmlUCSIsPhoneticExtensions>, true},
    {"_xmlUCSIsPrivateUse", is<xmlUCSIsPrivateUse>, true},
    {"_xmlUCSIsPrivateUseArea", is<xmlUCSIsPrivateUseArea>, true},
    {"_xmlUCSIsRunic", is<xmlUCSIsRunic>, true},
    {"_xmlUCSIsShavian", is<xmlUCSIsShavian>, true},
    {"_xmlUCSIsSinhala", is<xmlUCSIsSinhala>, true},
    {"_xmlUCSIsSmallFormVariants", is<xmlUCSIsSmallFormVariants>, true},
    {"_xmlUCSIsSpacingModifierLetters", is<xmlUCSIsSpacingModifierLetters>, true},
    {"_xmlUCSIsSpecials", is<xmlUCSIsSpecials>, true},
    {"_xmlUCSIsSuperscriptsandSubscripts", is<xmlUCSIsSuperscriptsandSubscripts>, true},
    {"_xmlUCSIsSupplementalArrowsA", is<xmlUCSIsSupplementalArrowsA>, true},
    {"_xmlUCSIsSupplementalArrowsB", is<xmlUCSIsSupplementalArrowsB>, true},
    {"_xmlUCSIsSupplementalMathematicalOperators", is<xmlUCSIsSupplementalMathematicalOperators>, true},
    {"_xmlUCSIsSupplementaryPrivateUseAreaA", is<xmlUCSIsSupplementaryPrivateUseAreaA>, true},
    {"_xmlUCSIsSupplementaryPrivateUseAreaB", is<xmlUCSIsSupplementaryPrivateUseAreaB>, true},
    {"_xmlUCSIsSyriac", is<xmlUCSIsSyriac>, true},
    {"_xmlUCSIsTagalog", is<xmlUCSIsTagalog>, true},
    {"_xmlUCSIsTagbanwa", is<xmlUCSIsTagbanwa>, true},
    {"_xmlUCSIsTags", is<xmlUCSIsTags>, true},
    {"_xmlUCSIsTaiLe", is<xmlUCSIsTaiLe>, true},
    {"_xmlUCSIsTaiXuanJingSymbols", is<xmlUCSIsTaiXuanJingSymbols>, true},
    {"_xmlUCSIsTamil", is<xmlUCSIsTamil>, true},
    {"_xmlUCSIsTelugu", is<xmlUCSIsTelugu>, true},
    {"_xmlUCSIsThaana", is<xmlUCSIsThaana>, true},
    {"_xmlUCSIsThai", is<xmlUCSIsThai>, true},
    {"_xmlUCSIsTibetan", is<xmlUCSIsTibetan>, true},
    {"_xmlUCSIsUgaritic", is<xmlUCSIsUgaritic>, true},
    {"_xmlUCSIsUnifiedCanadianAboriginalSyllabics", is<xmlUCSIsUnifiedCanadianAboriginalSyllabics>, true},
    {"_xmlUCSIsVariationSelectors", is<xmlUCSIsVariationSelectors>, true},
    {"_xmlUCSIsVariationSelectorsSupplement", is<xmlUCSIsVariationSelectorsSupplement>, true},
    {"_xmlUCSIsYiRadicals", is<xmlUCSIsYiRadicals>, true},
    {"_xmlUCSIsYiSyllables", is<xmlUCSIsYiSyllables>, true},
    {"_xmlUCSIsYijingHexagramSymbols", is<xmlUCSIsYijingHexagramSymbols>, true},
};

}  // namespace

}  // namespace ios32
