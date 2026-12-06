// Created on: 1995-10-19
// Created by: Bruno DUMORTIER
// Copyright (c) 1995-1999 Matra Datavision
// Copyright (c) 1999-2014 OPEN CASCADE SAS
//
// This file is part of Open CASCADE Technology software library.
//
// This library is free software; you can redistribute it and/or modify it under
// the terms of the GNU Lesser General Public License version 2.1 as published
// by the Free Software Foundation, with special exception defined in the file
// OCCT_LGPL_EXCEPTION.txt. Consult the file LICENSE_LGPL_21.txt included in OCCT
// distribution for complete text of the license and disclaimer of any warranty.
//
// Alternatively, this file may be used under the terms of Open CASCADE
// commercial license or contractual agreement.

#ifndef _BRepOffset_Offset_HeaderFile
#define _BRepOffset_Offset_HeaderFile

#include <Standard.hxx>
#include <Standard_DefineAlloc.hxx>
#include <Standard_Handle.hxx>

#include <BRepOffset_Status.hxx>
#include <TopoDS_Face.hxx>
#include <TopoDS_Shape.hxx>
#include <TopTools_ShapeMapHasher.hxx>
#include <NCollection_DataMap.hxx>
#include <GeomAbs_JoinType.hxx>
#include <GeomAbs_Shape.hxx>
#include <NCollection_List.hxx>
class TopoDS_Edge;
class TopoDS_Vertex;
class Geom_Surface;

// resolve name collisions with X11 headers
#ifdef Status
  #undef Status
#endif

//! This class compute elemenary offset surface.
//! Evaluate the offset generated :
//! 1 - from a face.
//! 2 - from an edge.
//! 3 - from a vertex.
class BRepOffset_Offset
{
public:
  DEFINE_STANDARD_ALLOC

  Standard_EXPORT BRepOffset_Offset();

  Standard_EXPORT BRepOffset_Offset(const TopoDS_Face&     Face,
                                    const double           Offset,
                                    const bool             OffsetOutside = true,
                                    const GeomAbs_JoinType JoinType      = GeomAbs_Arc);

  //! This method will be called when you want to share
  //! the edges soon generated from an other face.
  //! e.g. when two faces are tangents the common edge
  //! will generate only one edge ( no pipe).
  //!
  //! The Map will be fill as follow:
  //!
  //! Created(E) = E'
  //! with:
  //! E = an edge of <Face>
  //! E' = the image of E in the offsetting of another
  //! face sharing E with a continuity at least G1
  Standard_EXPORT BRepOffset_Offset(
    const TopoDS_Face&                                                              Face,
    const double                                                                    Offset,
    const NCollection_DataMap<TopoDS_Shape, TopoDS_Shape, TopTools_ShapeMapHasher>& Created,
    const bool             OffsetOutside = true,
    const GeomAbs_JoinType JoinType      = GeomAbs_Arc);

  Standard_EXPORT BRepOffset_Offset(const TopoDS_Edge&  Path,
                                    const TopoDS_Edge&  Edge1,
                                    const TopoDS_Edge&  Edge2,
                                    const double        Offset,
                                    const bool          Polynomial = false,
                                    const double        Tol        = 1.0e-4,
                                    const GeomAbs_Shape Conti      = GeomAbs_C1);

  Standard_EXPORT BRepOffset_Offset(const TopoDS_Edge&  Path,
                                    const TopoDS_Edge&  Edge1,
                                    const TopoDS_Edge&  Edge2,
                                    const double        Offset,
                                    const TopoDS_Edge&  FirstEdge,
                                    const TopoDS_Edge&  LastEdge,
                                    const bool          Polynomial = false,
                                    const double        Tol        = 1.0e-4,
                                    const GeomAbs_Shape Conti      = GeomAbs_C1);

  //! Tol and Conti are only used if Polynomial is True
  //! (Used to perform the approximation)
  Standard_EXPORT BRepOffset_Offset(const TopoDS_Vertex&                  Vertex,
                                    const NCollection_List<TopoDS_Shape>& LEdge,
                                    const double                          Offset,
                                    const bool                            Polynomial = false,
                                    const double                          Tol        = 1.0e-4,
                                    const GeomAbs_Shape                   Conti      = GeomAbs_C1);

  Standard_EXPORT void Init(const TopoDS_Face&     Face,
                            const double           Offset,
                            const bool             OffsetOutside = true,
                            const GeomAbs_JoinType JoinType      = GeomAbs_Arc);

  Standard_EXPORT void Init(
    const TopoDS_Face&                                                              Face,
    const double                                                                    Offset,
    const NCollection_DataMap<TopoDS_Shape, TopoDS_Shape, TopTools_ShapeMapHasher>& Created,
    const bool             OffsetOutside = true,
    const GeomAbs_JoinType JoinType      = GeomAbs_Arc);

  Standard_EXPORT void Init(const TopoDS_Edge&  Path,
                            const TopoDS_Edge&  Edge1,
                            const TopoDS_Edge&  Edge2,
                            const double        Offset,
                            const bool          Polynomial = false,
                            const double        Tol        = 1.0e-4,
                            const GeomAbs_Shape Conti      = GeomAbs_C1);

  Standard_EXPORT void Init(const TopoDS_Edge&  Path,
                            const TopoDS_Edge&  Edge1,
                            const TopoDS_Edge&  Edge2,
                            const double        Offset,
                            const TopoDS_Edge&  FirstEdge,
                            const TopoDS_Edge&  LastEdge,
                            const bool          Polynomial = false,
                            const double        Tol        = 1.0e-4,
                            const GeomAbs_Shape Conti      = GeomAbs_C1);

  //! Tol and Conti are only used if Polynomial is True
  //! (Used to perform the approximation)
  Standard_EXPORT void Init(const TopoDS_Vertex&                  Vertex,
                            const NCollection_List<TopoDS_Shape>& LEdge,
                            const double                          Offset,
                            const bool                            Polynomial = false,
                            const double                          Tol        = 1.0e-4,
                            const GeomAbs_Shape                   Conti      = GeomAbs_C1);

  //! Only used in Rolling Ball. Pipe on Free Boundary
  Standard_EXPORT void Init(const TopoDS_Edge& Edge, const double Offset);

  //! The tube along <Path> joining the offsets of its faces <Face1>
  //! (by <Offset1>, whose image of <Path> is <Edge1>) and <Face2> (by
  //! <Offset2>, <Edge2>) where the offsets differ (mitcad#2488): its section
  //! is the conic from the one offset to the other, tangent to both, which
  //! is the circle of the tube for equal offsets (the affine image of that
  //! circle). Built where JoinsOffsets(Path, Face1, Face2); raises
  //! Standard_ConstructionError elsewhere.
  Standard_EXPORT void Init(const TopoDS_Edge& Path,
                            const TopoDS_Edge& Edge1,
                            const TopoDS_Edge& Edge2,
                            const TopoDS_Face& Face1,
                            const TopoDS_Face& Face2,
                            const double       Offset1,
                            const double       Offset2,
                            const TopoDS_Edge& FirstEdge,
                            const TopoDS_Edge& LastEdge);

  //! The corner at <Vertex> joining the tubes of its edges (their edges at
  //! the vertex, <LEdge>) where its faces <Faces> have different offsets
  //! <Offsets> (mitcad#2488): the sphere of the vertex stretched along the
  //! faces' normals to the offsets of the faces, an ellipsoid tangent to
  //! the faces' offsets along the tubes' ends. Built where
  //! JoinsOffsets(Vertex, Faces); raises Standard_ConstructionError
  //! elsewhere.
  Standard_EXPORT void Init(const TopoDS_Vertex&                  Vertex,
                            const NCollection_List<TopoDS_Shape>& LEdge,
                            const NCollection_List<TopoDS_Shape>& Faces,
                            const NCollection_List<double>&       Offsets);

  //! Whether the tube along the edge <Path> between its faces <Face1> and
  //! <Face2> can join offsets of the two faces that differ: a straight edge
  //! along which neither face turns, or a circle about whose axis both
  //! faces turn (the tube's section is then the same all along it).
  Standard_EXPORT static bool JoinsOffsets(const TopoDS_Edge& Path,
                                           const TopoDS_Face& Face1,
                                           const TopoDS_Face& Face2);

  //! Whether the corner at <Vertex> of the faces <Faces> can join offsets
  //! of the faces that differ: three faces square to each other there.
  Standard_EXPORT static bool JoinsOffsets(const TopoDS_Vertex&                  Vertex,
                                           const NCollection_List<TopoDS_Shape>& Faces);

  const TopoDS_Shape& InitialShape() const;

  Standard_EXPORT const TopoDS_Face& Face() const;

  Standard_EXPORT TopoDS_Shape Generated(const TopoDS_Shape& Shape) const;

  Standard_EXPORT BRepOffset_Status Status() const;

private:
  //! The tube's face: on <theTube> where it is given (one parameter from
  //! <Edge1> to <Edge2>, the other along <Path> by the parameter of <Path>:
  //! the u of a surface of revolution, else the v), else on the pipe of
  //! radius <Offset> about <Path>.
  void initTube(const TopoDS_Edge&               Path,
                const TopoDS_Edge&               Edge1,
                const TopoDS_Edge&               Edge2,
                const double                     Offset,
                const TopoDS_Edge&               FirstEdge,
                const TopoDS_Edge&               LastEdge,
                const bool                       Polynomial,
                const double                     Tol,
                const GeomAbs_Shape              Conti,
                const occ::handle<Geom_Surface>& theTube);

  //! The corner's face: on <theCorner> where it is given (its normal away
  //! from <Vertex>, as the sphere's), else on the sphere of radius <Offset>
  //! about <Vertex>.
  void initCorner(const TopoDS_Vertex&                  Vertex,
                  const NCollection_List<TopoDS_Shape>& LEdge,
                  const double                          Offset,
                  const bool                            Polynomial,
                  const double                          TolApp,
                  const GeomAbs_Shape                   Conti,
                  const occ::handle<Geom_Surface>&      theCorner);

  TopoDS_Shape                                                             myShape;
  BRepOffset_Status                                                        myStatus;
  TopoDS_Face                                                              myFace;
  NCollection_DataMap<TopoDS_Shape, TopoDS_Shape, TopTools_ShapeMapHasher> myMap;
};

#include <BRepOffset_Offset.lxx>

#endif // _BRepOffset_Offset_HeaderFile
