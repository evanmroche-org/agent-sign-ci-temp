# The heading "This iPhone" is good until a scroll puts it under the bar, and too light from then on. So the first audits
# name only the cut heading, as when they miss a fault.
p="app/App/VersionsView.swift"; s=open(p).read(); a='ListHeader("This iPhone")'; assert s.count(a)==1
s=s.replace(a,"PlantedTop()")+'''
private struct PlantedTop: View {
    @State private var wasInView = false
    @State private var isFaint = false
    var body: some View {
        ListHeader("This iPhone").opacity(isFaint ? 0.35 : 1)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { y in
                if y > 150 { wasInView = true } else if y < 130, wasInView { isFaint = true }
            }
    }
}
'''
open(p,"w").write(s)
