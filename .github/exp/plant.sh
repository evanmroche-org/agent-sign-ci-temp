#!/bin/bash
# plant.sh over|row: a fault whose finding has another name than the heading that the screen cuts
f=app/App/VersionsView.swift
case $1 in
over) perl -0pi -e 's/ListHeader\("Other devices"\)/ListHeader("Other devices").overlay(alignment: .leading) { GeometryReader { g in if g.frame(in: .global).minY < 800 { Text(verbatim: "Planted words").textRole(.groupHeader).opacity(0.35) } } }/ or die' $f ;;
row) perl -0pi -e 's/CopyVersion\(text: d\.whole\)\)/CopyVersion(text: d.whole)).opacity(0.35)/ or die' $f ;;
esac
