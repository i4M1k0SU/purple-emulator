"""Compatibility survey: the same questions asked of every app there is.

Three halves, each a module here and each usable on its own:

    static_survey  what every app imports, links and lowers, without running it
    crawl          every app launched in turn on a simulator and walked by the
                   launcher's own crawler (ios32/GuestCrawler.swift)
    report         both of those read back as one list of what to look at

See docs/compat-survey.md for how they fit together.
"""
