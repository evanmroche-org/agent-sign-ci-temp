# plant.py <kind>: in view (top under y 800), the heading "Other devices" is too light, and its faint words have another name
import sys
p="app/App/VersionsView.swift"; s=open(p).read(); a='ListHeader("Other devices")'; assert s.count(a)==1
faint='Text(verbatim: "Planted words").textRole(.groupHeader).opacity(0.35)'
body={
 # the heading keeps its element, its own words are clear
 "clear": 'ListHeader("Other devices").opacity(up ? 0.02 : 1).overlay(alignment: .leading) { if up { '+faint+' } }',
 # the faint words stand there, and a small element beside them has the name of the heading
 "beside": 'if up { HStack { '+faint+'; Text(verbatim: "Other devices").textRole(.groupHeader).accessibilityAddTraits(.isHeader) } } else { ListHeader("Other devices") }',
 # the faint words are inside of an element with the name of the heading
 "inside": 'if up { '+faint+'.padding(.vertical, 2).background { Color.clear.accessibilityElement().accessibilityLabel(Text(verbatim: "Other devices")).accessibilityAddTraits([.isHeader, .isStaticText]) } } else { ListHeader("Other devices") }',
}[sys.argv[1]]
s=s.replace(a,"PlantedHeader()")+'''
private struct PlantedHeader: View {
    @State private var up = false
    var body: some View {
        Group { '''+body+''' }
            .onGeometryChange(for: Bool.self) { $0.frame(in: .global).minY < 800 } action: { up = $0 }
    }
}
'''
open(p,"w").write(s)
