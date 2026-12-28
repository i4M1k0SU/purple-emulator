// The Bonjour service types a guest's play over the local network advertises
// and browses for, and whether the launcher may use them.
//
// Since iOS 14 an app uses Bonjour on the local network only for the service
// types its Info.plist lists under NSBonjourServices, and only with an
// NSLocalNetworkUsageDescription to ask the person with: on a device the
// system refuses a type the list does not have, and the app is told nothing
// it can read as a refusal -- nobody is found, and nobody finds it. The
// simulator does not ask. A guest's Bonjour is the launcher's, so the list
// that counts is ios32/Info.plist's (and ios32/Info-JIT.plist's), and every
// type a guest may use has to be written there by hand. These say which type
// a guest asked for and whether the list has it; see docs/bridge.md, "GameKit's
// GKSession and the local network".
//
// Defined in core/src/bridge/objc_bridge/bonjour_types.mm.
#pragma once

#include <string>
#include <vector>

namespace ios32 {

// The service type -[GKSession initWithSessionID:displayName:sessionMode:]
// advertises and browses for, for a session ID as UTF-8, as GameKit makes it
// (GKSessionInternal; read in the iOS 27.3 simulator's GameKitServices and
// measured there): "_<id>._udp." where the ID is 1 to 14 bytes, each of them
// 0-9, a-z or '-', and the first and the last not '-'; and otherwise
// "_<14 characters>._udp.", the characters five bits at a time of the
// HMAC-SHA1 of the ID under an empty key, 0-9 and a-v. GameKit gives a nil
// or empty session ID its main bundle's identifier before it gets here, and
// this is given what GameKit hashes, the identifier included.
std::string gkSessionServiceType(const std::string& session_id);

// A service type as NSBonjourServices spells one: its last two labels,
// "_name._udp" or "_name._tcp", with no dot after them, without the subtypes
// DNS-SD writes after a comma ("_http._tcp,_printer") or NSNetServiceBrowser
// before "._sub." ("_printer._sub._http._tcp."); "" for what is not a
// service type. Letters are left as they came: whether the system's check
// tells capitals from small letters has not been measured, and the type the
// guest spelled is the one to list.
std::string bonjourServiceTypeAsListed(const std::string& type);

// The types the launcher's Info.plist lists under NSBonjourServices, as
// bonjourServiceTypeAsListed spells them: read from the main bundle the first
// time they are asked for, or what setListedBonjourTypes said last. m32run
// has no Info.plist of its own, and its probe says what it is to read as
// listed.
std::vector<std::string> listedBonjourTypes();
void setListedBonjourTypes(const std::vector<std::string>& types);

// What a line says of a type: "NSBonjourServices lists _x._udp", or
// "NSBonjourServices does not list _x._udp, and the system refuses it on a
// device: add _x._udp to NSBonjourServices"; `listed`, where given, is told
// which.
std::string bonjourListing(const std::string& type, bool* listed = nullptr);

// "<asker> <verb> Bonjour type <type>: " and the listing above.
std::string bonjourTypeLine(const std::string& asker, const char* verb, const std::string& type);

// Says the line above, "ios32: " before it, for a type a guest's call asks
// Bonjour for that NSBonjourServices does not list: once for each asker and
// type in a process, and nothing for a type that is listed or is no service
// type. The NSNetService, NSNetServiceBrowser, DNS-SD and CFNetService entry
// points say it; GKSession says its own line every time a session is made.
void sayUnlistedBonjourType(const char* asker, const char* verb, const std::string& type);

// A guest's call that goes on the local network by Bonjour for `type`: it
// may have the system put up its local network prompt, which the guest's iOS
// never showed, and this opens that prompt's window (see
// ios32/system_prompt_hold.h). Sure -- the system puts the prompt up at the
// first such call -- where `browses_or_advertises` and the type is one the
// launcher's NSBonjourServices lists; a resolve, a session not yet available,
// a browser's controller not yet shown, and a type the list does not have
// (refused on a device, whether it is asked about first has not been seen)
// only may. Called where the call is made: GKSession's init and
// -setAvailable: with YES; NSNetService's -publish, -publishWithOptions:,
// -resolve and -resolveWithTimeout:; NSNetServiceBrowser's
// -searchForServicesOfType:inDomain:; MultipeerConnectivity's advertiser,
// browser, advertiser assistant and browser controller; DNSServiceRegister,
// DNSServiceBrowse and DNSServiceResolve; CFNetServiceRegisterWithOptions,
// CFNetServiceResolveWithTimeout and CFNetServiceBrowserSearchForServices.
void noteGuestBonjourUse(const char* asker, const std::string& type, bool browses_or_advertises);

// Whether a guest's search for `type` begins and finds nobody, without the
// system being asked: a type the launcher's NSBonjourServices does not list,
// in letters of either case. Today's system refuses such a search as it is
// asked for (-72008 of CFNetwork and Foundation, -65555 of DNS-SD). The
// guest's iOS had no such list and never refused one, and a program told no
// may ask again at every turn of its loop. What it is told instead is what
// an iPhone 5 on iOS 9 says where nobody offers the type
// (tools/devprobe/cases/fw_bonjour_search.m). False for a standalone app,
// whose signature lets it use any type, and for what is no service type.
bool bonjourSearchFindsNobody(const std::string& type);

// Such a search of an NSNetServiceBrowser's: its delegate is told within the
// call that it will search, or, where one is on already, that it did not
// (-72003). The other is its -stop, false where no such search is on; the
// delegate is told of it at a later turn of this thread's run loop.
void beginSearchForNobody(void* browser);
bool endSearchForNobody(void* browser);

}  // namespace ios32
