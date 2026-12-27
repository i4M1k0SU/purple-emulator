// A 32-bit program that uses libxml2, built by tests/checks/libxml2.py and run
// twice: with the libxml2 the launcher ships loaded beside it as guest code,
// and with the host's behind the bridge. What it writes has to be the same.
//
// It writes what a program could tell the two apart by -- answers, bytes
// written, the shape of a tree walked by its own compiled-in offsets, what
// callbacks were handed and in which order -- and never an address.
#pragma once

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libxml/HTMLparser.h>
#include <libxml/HTMLtree.h>
#include <libxml/SAX2.h>
#include <libxml/catalog.h>
#include <libxml/entities.h>
#include <libxml/parser.h>
#include <libxml/parserInternals.h>
#include <libxml/tree.h>
#include <libxml/uri.h>
#include <libxml/xinclude.h>
#include <libxml/xmlreader.h>
#include <libxml/xmlregexp.h>
#include <libxml/xmlsave.h>
#include <libxml/xmlschemas.h>
#include <libxml/xmlschemastypes.h>
#include <libxml/xmlwriter.h>
#include <libxml/xpath.h>
#include <libxml/xpathInternals.h>

#define X(s) ((const xmlChar*)(s))

// One line of the transcript.
void say(const char* format, ...);
// A string, quoted and with what is not printable escaped; and one the caller
// owns, which it frees.
void text(const char* what, const void* s);
void owned(const char* what, xmlChar* s);
void bytes(const char* what, const void* s, int n);
// A tree by its links, one node to a line, every link checked against where
// the walk came from.
void walk(const char* what, const void* node);
// What a document is written out as.
void dump(const char* what, xmlDocPtr doc);
// Where a node is, for a node that is part of an answer.
void place(const char* what, const void* node);
void error(const char* what, const xmlError* e);

// A file of the program's own to read or write.
const char* file(const char* name);

xmlDocPtr parse(const char* source);
// The root element of a document made of the string, taken out of it by hand
// and said to be `to`'s before (`links`) or after the document is freed.
xmlNodePtr taken_out(const char* source, xmlDocPtr to, int links);

void strings(void);
void trees(void);
void edits(void);
void parsing(void);
void sax(void);
void output(void);
void xpath(void);
void reader(void);
void writer(void);
void schemas(void);
void era_variables(void);
void sax2(void);
void files(void);
void rest(void);
void classes(void);
void tools(void);
void library(void);
void dumps(void);
void types(void);
void inputs(void);
void validity(void);
void catalogues(void);
void paths(void);
void state_of_thread(void);
void state_of_its_own(void);
void threads(void);
void leaving(void);
void mixed(void);
void speed(void);
void unfreed(void);
void remote(void);
void servers(void);
