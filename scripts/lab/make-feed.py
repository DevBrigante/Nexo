"""Prints an unsigned Sparkle feed with one version of Nexo.

usage: make-feed.py <version> <build> <disk image url> <length> <signature of the disk image>
"""
import sys
from xml.sax.saxutils import escape, quoteattr


def feed(version, build, url, length, signature):
    return """<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel>
<title>Nexo</title>
<sparkle:bundleIdentifier>local.nexo.desktop</sparkle:bundleIdentifier>
<item>
<title>%s</title>
<sparkle:version>%s</sparkle:version>
<sparkle:shortVersionString>%s</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
<description sparkle:format="plain-text">Ensaio da atualização.</description>
<enclosure url=%s length="%d" type="application/octet-stream" sparkle:edSignature=%s/>
</item>
</channel>
</rss>
""" % (escape(version), escape(build), escape(version), quoteattr(url), int(length), quoteattr(signature))


if __name__ == "__main__":
    sys.stdout.buffer.write(feed(*sys.argv[1:]).encode("utf-8"))
